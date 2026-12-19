import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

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
import 'package:grassbag/ui/settings/settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

bool _fontsLoaded = false;
const List<String> _kFallbackFamilies = ['HiraginoSansGB', 'ArialUnicode'];

Future<void> _loadRealMacOsFontsIfPresent() async {
  if (_fontsLoaded) return;
  _fontsLoaded = true;

  Future<void> loadSingle(String family, String path) async {
    final f = File(path);
    if (!f.existsSync()) return;
    try {
      final bytes = await f.readAsBytes();
      final loader = FontLoader(family)
        ..addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
      await loader.load();
    } catch (_) {
      // Gracefully fall back on non-macOS or restricted CI hosts.
    }
  }

  await loadSingle('Roboto', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('.AppleSystemUIFont', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('CupertinoSystemText', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('CupertinoSystemDisplay', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('monospace', '/System/Library/Fonts/SFNSMono.ttf');
  await loadSingle('HiraginoSansGB', '/System/Library/Fonts/Hiragino Sans GB.ttc');
  await loadSingle(
    'ArialUnicode',
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  );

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
                await loadSingle(
                  'packages/cupertino_icons/CupertinoIcons',
                  ttf.path,
                );
                await loadSingle('CupertinoIcons', ttf.path);
              }
            }
            break;
          }
        }
      }
    } catch (_) {}
  }

  final candidateMaterialPaths = <String>[
    if (Platform.environment['FLUTTER_ROOT'] != null)
      '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
    '/Users/cake/flutter/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
  ];
  var dir = File(Platform.resolvedExecutable).parent;
  for (var i = 0; i < 8; i++) {
    candidateMaterialPaths.add(
      '${dir.path}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
    );
    candidateMaterialPaths.add(
      '${dir.path}/artifacts/material_fonts/MaterialIcons-Regular.otf',
    );
    if (dir.parent.path == dir.path) break;
    dir = dir.parent;
  }
  for (final p in candidateMaterialPaths) {
    if (File(p).existsSync()) {
      await loadSingle('MaterialIcons', p);
      break;
    }
  }
}

Capabilities _mockCapabilities(String hostName) => Capabilities.fromJson({
      'v': 1,
      'bridgeMode': 'lan',
      'bootId': 'r16-b2-boot',
      'dshVersion': '0.3.0-rc.2',
      'endpointsCount': 219,
      'host': {'name': hostName, 'isLocalAndroid': false},
      'domains': {
        for (final key in [
          'chat',
          'files',
          'terminal',
          'subagents',
          'jobs',
          'schedule',
          'plugins',
          'settings',
          'sdui',
          'webTicket',
          'experimental',
        ])
          key: {'ok': true},
        'phoneTools': {'ok': false, 'reason': 'not-android-host'},
      },
    });

ManagedHost _mockConnectedHost() => const ManagedHost(
      id: 'studio-mac',
      isLocal: false,
      name: 'StudioMac',
      address: 'http://192.168.1.42:3081',
      latency: '6ms',
      online: true,
      bridged: true,
      dshVersion: '0.3.0-rc.2',
    );

ProviderContainer _makeContainer({
  GrassBagGlassTier tier = GrassBagGlassTier.frosted,
  GrassBagAccent accent = GrassBagAccent.teal,
  bool darkMode = false,
}) {
  final ctrl = GrassBagController();
  final container = ProviderContainer(
    overrides: [appProvider.overrideWith((_) => ctrl)],
  );
  ctrl.setGlassTier(tier);
  final local = ctrl.state.localHost;
  final host = _mockConnectedHost();
  ctrl.state = ctrl.state.copyWith(
    hosts: [local, host],
    activeHostId: host.id,
    connectionPhase: ConnectionPhase.connected,
    liveCapabilities: _mockCapabilities(host.name),
    initialDomainsHydrated: true,
    accent: accent,
    isDark: darkMode,
    accountSnapshot: const {
      'state': {
        'links': {'account': 'https://example.com/account'},
        'profile': {'name': 'GrassBag Studio', 'email': 'studio@example.com'},
        'balance': {'available': '128.40', 'currency': 'CNY'},
      },
    },
    dshSettingsSections: const [
      DshSettingsSectionManifest(
        id: 'general',
        title: '通用与对话',
        subtitle: '',
        icon: 'chat',
        group: 'dsh',
        order: 1,
        namespaces: ['general'],
      ),
      DshSettingsSectionManifest(
        id: 'models',
        title: '模型与渠道',
        subtitle: '',
        icon: 'sparkles',
        group: 'dsh',
        order: 2,
        namespaces: ['models'],
      ),
      DshSettingsSectionManifest(
        id: 'mcp',
        title: 'MCP 工具服务',
        subtitle: '',
        icon: 'mcp',
        group: 'capabilities',
        order: 3,
        namespaces: ['mcp-manager'],
      ),
      DshSettingsSectionManifest(
        id: 'plugins',
        title: '插件与扩展',
        subtitle: '',
        icon: 'plugins',
        group: 'capabilities',
        order: 4,
        namespaces: ['plugins'],
      ),
    ],
  );
  return container;
}

ThemeData _buildTheme(Brightness brightness, GrassBagAccent accent) {
  final tokens = GrassBagTokens.resolve(accent, brightness);
  final baseTheme = tokens.toMaterialTheme();
  return baseTheme.copyWith(
    textTheme: baseTheme.textTheme.apply(
      fontFamily: 'Roboto',
      fontFamilyFallback: _kFallbackFamilies,
    ),
  );
}

Future<void> _pumpSplitSettings(
  WidgetTester tester, {
  required Brightness brightness,
  required SettingsSection initialSection,
  required GlobalKey boundaryKey,
  GrassBagGlassTier tier = GrassBagGlassTier.frosted,
  GrassBagAccent accent = GrassBagAccent.teal,
  bool disableAnimations = false,
  Size logicalSize = const Size(1180, 820),
}) async {
  tester.view.devicePixelRatio = 2.0;
  tester.view.physicalSize = Size(
    logicalSize.width * 2.0,
    logicalSize.height * 2.0,
  );
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });

  final container = _makeContainer(
    tier: tier,
    accent: accent,
    darkMode: brightness == Brightness.dark,
  );
  addTearDown(container.dispose);

  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: _buildTheme(brightness, accent),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            disableAnimations: disableAnimations,
          ),
          child: child!,
        ),
        home: DefaultTextStyle.merge(
          style: const TextStyle(fontFamilyFallback: _kFallbackFamilies),
          child: GrassBagGlassTierScope(
            tier: tier,
            child: RepaintBoundary(
              key: boundaryKey,
              child: SettingsPage(
                key: ValueKey('settings-$brightness-$initialSection-$tier'),
                initialSection: initialSection,
                onOpenWebUi: () {},
              ),
            ),
          ),
        ),
      ),
    ),
  );

  await tester.pump(const Duration(milliseconds: 260));
  await tester.pump(const Duration(milliseconds: 260));
}

Future<void> _captureBoundaryPng(
  WidgetTester tester,
  GlobalKey boundaryKey,
  String outputPath,
) async {
  await tester.runAsync(() async {
    final boundary =
        boundaryKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = await boundary.toImage(pixelRatio: 2.0);
    final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    final bytes = byteData!.buffer.asUint8List();
    final outFile = File(outputPath);
    outFile.parent.createSync(recursive: true);
    await outFile.writeAsBytes(bytes, flush: true);
  });
}

bool _isDiagonalGradient(Gradient? gradient) {
  if (gradient is! LinearGradient) return false;
  return gradient.begin == Alignment.topLeft &&
      gradient.end == Alignment.bottomRight;
}

bool _isVerticalOrSolidGradient(Gradient? gradient) {
  if (gradient == null) return true;
  if (gradient is! LinearGradient) return false;
  return gradient.begin == Alignment.topCenter &&
      gradient.end == Alignment.bottomCenter;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final captureDir = Platform.environment['R16_B2_CAPTURE_DIR']?.trim() ?? '';
  final captureStage = Platform.environment['R16_B2_CAPTURE_STAGE']?.trim() ?? '';
  final verifyPolished = captureStage != 'before';

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagController.disableAutoAppUpdateCheck = true;
  });

  tearDown(() {
    GrassBagController.disableAutoAppUpdateCheck = false;
    GrassBagStorage.instance.resetCacheForTest();
  });

  testWidgets(
    'Split rail, account card, icon badges & optical card satisfy liquid glass polish invariants',
    (tester) async {
      if (captureDir.isNotEmpty) {
        await tester.runAsync(_loadRealMacOsFontsIfPresent);
      }

      for (final brightness in [Brightness.light, Brightness.dark]) {
        final modeName = brightness == Brightness.light ? 'light' : 'dark';

        // 1. Appearance section (unselected account card + selected split rail + optics card)
        final appearanceKey = GlobalKey();
        await _pumpSplitSettings(
          tester,
          brightness: brightness,
          initialSection: SettingsSection.appearance,
          boundaryKey: appearanceKey,
        );
        expect(tester.takeException(), isNull);

        final selectedRailFinder =
            find.byKey(const ValueKey('settings-split-selected-rail'));
        expect(selectedRailFinder, findsOneWidget);
        final selectedRail = tester.widget<AnimatedContainer>(selectedRailFinder);
        final selectedDeco = selectedRail.decoration! as ShapeDecoration;
        expect(selectedDeco.shadows, isNull);
        expect(
          (selectedDeco.shape as RoundedSuperellipseBorder).borderRadius,
          BorderRadius.circular(13.0),
        );

        final accountRowFinder =
            find.byKey(const ValueKey('settings-hero-account-row'));
        expect(accountRowFinder, findsOneWidget);
        final accountAnimated = find
            .descendant(
              of: accountRowFinder,
              matching: find.byType(AnimatedContainer),
            )
            .evaluate()
            .first
            .widget as AnimatedContainer;
        final accountDeco = accountAnimated.decoration! as ShapeDecoration;

        final avatarBadgeFinder =
            find.byKey(const ValueKey('settings-hero-avatar-badge'));
        final avatarCircle = find
            .descendant(
              of: avatarBadgeFinder,
              matching: find.byType(Container),
            )
            .evaluate()
            .map((e) => e.widget as Container)
            .firstWhere((c) => c.decoration is BoxDecoration &&
                (c.decoration! as BoxDecoration).shape == BoxShape.circle);
        final avatarDeco = avatarCircle.decoration! as BoxDecoration;

        if (verifyPolished) {
          expect(
            _isDiagonalGradient(selectedDeco.gradient),
            isFalse,
            reason: 'Selected split rail must not use 45° diagonal gradient ($modeName)',
          );
          expect(
            _isVerticalOrSolidGradient(selectedDeco.gradient),
            isTrue,
            reason: 'Selected split rail should use vertical optical transition or solid ($modeName)',
          );
          expect(
            (accountDeco.shape as RoundedSuperellipseBorder).side,
            BorderSide.none,
            reason: 'Unselected split account card must drop redundant inner border ($modeName)',
          );
          expect(
            _isDiagonalGradient(avatarDeco.gradient),
            isFalse,
            reason: 'Split account avatar badge must not use 45° diagonal gradient ($modeName)',
          );
          expect(
            _isVerticalOrSolidGradient(avatarDeco.gradient),
            isTrue,
            reason: 'Split account avatar badge should use vertical optical transition or solid ($modeName)',
          );
        }

        // Check all split rail icon badges (29x29 ShapeDecoration containers)
        if (verifyPolished) {
          final sidebarFinder = find.byKey(const ValueKey('settings-split-sidebar'));
          if (sidebarFinder.evaluate().isNotEmpty) {
            final badgeDecorations = find
                .descendant(
                  of: sidebarFinder,
                  matching: find.byType(Container),
                )
                .evaluate()
                .map((e) => e.widget as Container)
                .where((c) =>
                    c.constraints?.maxWidth == 29 &&
                    c.constraints?.maxHeight == 29 &&
                    c.decoration is ShapeDecoration)
                .map((c) => c.decoration! as ShapeDecoration)
                .toList();
            for (final deco in badgeDecorations) {
              expect(
                _isDiagonalGradient(deco.gradient),
                isFalse,
                reason: 'Split rail icon badge must not use 45° diagonal gradient ($modeName)',
              );
              expect(
                _isVerticalOrSolidGradient(deco.gradient),
                isTrue,
                reason: 'Split rail icon badge should use vertical gradient or solid ($modeName)',
              );
            }
          }
        }

        if (captureDir.isNotEmpty) {
          await _captureBoundaryPng(
            tester,
            appearanceKey,
            '$captureDir/split_appearance_$modeName.png',
          );
        }

        // Scroll detail pane down to theme color swatches & verify swatch dots
        final detailScrollables = find.byType(Scrollable).evaluate().toList();
        if (detailScrollables.isNotEmpty) {
          final swatchLabel = find.text('主题色');
          if (swatchLabel.evaluate().isNotEmpty) {
            await tester.ensureVisible(swatchLabel);
            await tester.pump(const Duration(milliseconds: 220));
          }
        }
        expect(tester.takeException(), isNull);

        // Locate selected theme swatch checkmark and its 22x22 dot container
        final chkFinder = find.byKey(const ValueKey('sw-chk'));
        expect(chkFinder, findsOneWidget);
        final dotContainer = find
            .ancestor(of: chkFinder, matching: find.byType(AnimatedContainer))
            .evaluate()
            .map((e) => e.widget as AnimatedContainer)
            .firstWhere((c) => c.decoration is BoxDecoration);
        final dotDeco = dotContainer.decoration! as BoxDecoration;

        if (verifyPolished) {
          expect(
            dotDeco.boxShadow,
            isNull,
            reason: 'Selected theme swatch must remove colored diffused BoxShadow ($modeName)',
          );
          expect(
            dotDeco.border,
            isNull,
            reason: 'Selected theme swatch in frosted tier drops hard Border.all in favor of FresnelRim ($modeName)',
          );
          final swatchRim = find
              .ancestor(of: chkFinder, matching: find.byType(CustomPaint))
              .evaluate()
              .map((e) => e.widget as CustomPaint)
              .firstWhere((cp) => cp.foregroundPainter is GrassBagFresnelRimPainter);
          final rimPainter = swatchRim.foregroundPainter! as GrassBagFresnelRimPainter;
          expect(
            rimPainter.isCircle,
            isTrue,
            reason: 'Selected theme swatch must use GrassBagFresnelRimPainter(isCircle: true) ($modeName)',
          );
          expect(
            rimPainter.frosted,
            isTrue,
            reason: 'Frosted tier theme swatch FresnelRim must match frosted state ($modeName)',
          );
        }

        if (captureDir.isNotEmpty) {
          await _captureBoundaryPng(
            tester,
            appearanceKey,
            '$captureDir/split_swatches_$modeName.png',
          );
        }

        // 2. Account section (selected account card + 52x52 hero avatar)
        final accountKey = GlobalKey();
        await _pumpSplitSettings(
          tester,
          brightness: brightness,
          initialSection: SettingsSection.account,
          boundaryKey: accountKey,
        );
        expect(tester.takeException(), isNull);

        final selectedAcctRail = tester.widget<AnimatedContainer>(
          find.byKey(const ValueKey('settings-split-selected-rail')),
        );
        final selectedAcctDeco = selectedAcctRail.decoration! as ShapeDecoration;

        // Locate 52x52 account hero avatar inside detail pane
        final heroAvatars = find
            .byType(Container)
            .evaluate()
            .map((e) => e.widget as Container)
            .where((c) =>
                c.constraints?.maxWidth == 52 &&
                c.constraints?.maxHeight == 52 &&
                c.decoration is BoxDecoration &&
                (c.decoration! as BoxDecoration).shape == BoxShape.circle)
            .toList();
        expect(heroAvatars, isNotEmpty);
        final heroAvatarDeco = heroAvatars.first.decoration! as BoxDecoration;

        if (verifyPolished) {
          expect(
            _isDiagonalGradient(selectedAcctDeco.gradient),
            isFalse,
            reason: 'Selected split account card must not use 45° diagonal gradient ($modeName)',
          );
          expect(
            _isVerticalOrSolidGradient(selectedAcctDeco.gradient),
            isTrue,
            reason: 'Selected split account card should use vertical optical transition ($modeName)',
          );
          expect(
            _isDiagonalGradient(heroAvatarDeco.gradient),
            isFalse,
            reason: 'Account hero avatar must not use 45° diagonal gradient ($modeName)',
          );
          expect(
            _isVerticalOrSolidGradient(heroAvatarDeco.gradient),
            isTrue,
            reason: 'Account hero avatar should use vertical optical transition ($modeName)',
          );
          expect(
            heroAvatarDeco.boxShadow,
            isNull,
            reason: 'Account hero avatar must remove colored diffused BoxShadow ($modeName)',
          );
        }

        if (captureDir.isNotEmpty) {
          await _captureBoundaryPng(
            tester,
            accountKey,
            '$captureDir/split_account_$modeName.png',
          );
        }
      }
    },
  );

  testWidgets(
    'Solid fallback tier and reduceMotion render appearance, optics card, swatches & account cleanly',
    (tester) async {
      final fallbackAppearanceKey = GlobalKey();
      await _pumpSplitSettings(
        tester,
        brightness: Brightness.light,
        initialSection: SettingsSection.appearance,
        boundaryKey: fallbackAppearanceKey,
        tier: GrassBagGlassTier.solid,
        disableAnimations: true,
      );
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('settings-split-selected-rail')), findsOneWidget);
      expect(find.byKey(const ValueKey('sw-chk')), findsOneWidget);

      if (captureDir.isNotEmpty) {
        await tester.runAsync(_loadRealMacOsFontsIfPresent);
        await _captureBoundaryPng(
          tester,
          fallbackAppearanceKey,
          '$captureDir/split_solid_fallback_light.png',
        );
      }

      final fallbackAccountKey = GlobalKey();
      await _pumpSplitSettings(
        tester,
        brightness: Brightness.dark,
        initialSection: SettingsSection.account,
        boundaryKey: fallbackAccountKey,
        tier: GrassBagGlassTier.solid,
        disableAnimations: true,
      );
      expect(tester.takeException(), isNull);

      final heroAvatars = find
          .byType(Container)
          .evaluate()
          .map((e) => e.widget as Container)
          .where((c) =>
              c.constraints?.maxWidth == 52 &&
              c.constraints?.maxHeight == 52 &&
              c.decoration is BoxDecoration &&
              (c.decoration! as BoxDecoration).shape == BoxShape.circle)
          .toList();
      expect(heroAvatars, isNotEmpty);
      if (verifyPolished) {
        final deco = heroAvatars.first.decoration! as BoxDecoration;
        expect(deco.boxShadow, isNull);
        expect(_isDiagonalGradient(deco.gradient), isFalse);
      }
    },
  );

  test('settings_page.dart removes 45° prismHair slashes, diagonal gradients & dirty colored BoxShadows', () {
    if (!verifyPolished) return;
    final src = File('lib/ui/settings/settings_page.dart').readAsStringSync();

    // 1. No hand-drawn 45° prismHair specular slashes in _DioramaOpticsBackdropPainter
    expect(src.contains('prismHair'), isFalse);

    // 2. No LinearGradient with topLeft -> bottomRight anywhere in settings_page.dart
    final diagonalGradientPattern = RegExp(
      r'LinearGradient\([^)]*begin:\s*Alignment\.topLeft[^)]*end:\s*Alignment\.bottomRight',
      dotAll: true,
    );
    expect(
      diagonalGradientPattern.hasMatch(src),
      isFalse,
      reason: 'settings_page.dart must not contain 45° topLeft->bottomRight LinearGradient',
    );

    // 3. No dirty high-alpha colored BoxShadow (alpha 0.30 / 0.38)
    expect(src.contains('BoxShadow('), isFalse);

    // 4. Unselected split account card no longer uses Color(0x120E1E32) border inside ShapeDecoration
    final acctBorderPattern = RegExp(
      r"settings-hero-account-row[\s\S]{0,1600}Color\(0x120E1E32\)",
    );
    expect(
      acctBorderPattern.hasMatch(src),
      isFalse,
      reason: 'Split account card must not carry redundant Color(0x120E1E32) inner border',
    );
  });
}
