import 'dart:async';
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
import 'package:grassbag/ui/common/remote_host_connect_card.dart';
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

  // Resolve cupertino_icons font from .dart_tool/package_config.json.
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

  // Resolve MaterialIcons font from Flutter SDK if present.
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

class _PairingStagingController extends GrassBagController {
  _PairingStagingController({
    this.holdStage = PairingStage.authorizing,
  });

  final PairingStage holdStage;
  final List<Completer<RemoteConnectOutcome>> _pending = [];

  void releaseAll() {
    for (final c in _pending) {
      if (!c.isCompleted) {
        c.complete(
          const RemoteConnectOutcome(
            diagnosis: RemoteHostDiagnosis(
              kind: RemoteDiagnosisKind.unreachable,
              title: '已取消',
              message: '已取消',
            ),
            connected: false,
            cancelled: true,
          ),
        );
      }
    }
    _pending.clear();
  }

  @override
  Future<RemoteConnectOutcome> connectRemoteInput(
    String rawInput, {
    String? name,
    String? token,
    String? pairCode,
    String? cookie,
    String kernelId = ManagedHost.defaultKernelId,
    String authMode = ManagedHost.defaultAuthMode,
    String? authUsername,
    String? activeProfile,
    String? refreshToken,
    String? loginId,
    String? authMeta,
    bool allowBadCertificates = false,
    bool allowInsecurePublicHttp = false,
    bool saveIfNeedsAuth = false,
    bool switchOnSuccess = true,
    void Function(PairingStage stage, {String? computerName})? onStageChanged,
    bool Function()? isCancelled,
  }) {
    final hostName =
        (name != null && name.trim().isNotEmpty) ? name.trim() : 'StudioMac';
    onStageChanged?.call(PairingStage.connecting, computerName: hostName);
    if (holdStage == PairingStage.authorizing ||
        holdStage == PairingStage.openingSession) {
      onStageChanged?.call(PairingStage.authorizing, computerName: hostName);
    }
    if (holdStage == PairingStage.openingSession) {
      onStageChanged?.call(PairingStage.openingSession, computerName: hostName);
    }
    final completer = Completer<RemoteConnectOutcome>();
    _pending.add(completer);
    return completer.future;
  }
}

Capabilities _mockCapabilities({
  required String hostName,
  bool direct = false,
}) =>
    Capabilities.fromJson({
      'v': 1,
      'bridgeMode': direct ? 'direct' : 'lan',
      'bootId': 'u2-golden-boot',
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

List<DshSettingsNamespace> _mockNamespaces() => [
      for (var i = 0; i < 12; i++)
        DshSettingsNamespace(
          ns: 'module-$i',
          title: '模块 $i',
          group: 'core',
          subtitle: '配置模块',
          schema: const {'type': 'object', 'properties': {}},
          value: const {},
        ),
    ];

ManagedHost _remoteHost({
  String id = 'studio-mac',
  String name = 'StudioMac',
  String address = 'http://192.168.1.42:3081',
  bool online = true,
  bool bridged = true,
  bool directMode = false,
  String? lastError,
  String? lastErrorCode,
}) =>
    ManagedHost(
      id: id,
      isLocal: false,
      name: name,
      address: address,
      latency: online ? '6ms' : '',
      online: online,
      bridged: bridged,
      directMode: directMode,
      dshVersion: '0.3.0-rc.2',
      lastError: lastError,
      lastErrorCode: lastErrorCode,
    );

ProviderContainer _makeConfiguredContainer({
  required ManagedHost activeHost,
  required ConnectionPhase phase,
  Capabilities? caps,
  bool hydrated = true,
  PairingStage holdStage = PairingStage.authorizing,
  List<DshSettingsSectionManifest> dshSettingsSections = const [],
}) {
  final ctrl = _PairingStagingController(holdStage: holdStage);
  final container = ProviderContainer(
    overrides: [appProvider.overrideWith((_) => ctrl)],
  );
  ctrl.setGlassTier(GrassBagGlassTier.frosted);
  final local = ctrl.state.localHost;
  ctrl.state = ctrl.state.copyWith(
    hosts: [local, activeHost],
    activeHostId: activeHost.id,
    connectionPhase: phase,
    liveCapabilities: caps,
    clearLiveCapabilities: caps == null,
    initialDomainsHydrated: hydrated,
    dshNamespaces: hydrated ? _mockNamespaces() : const [],
    dshSettingsSections: dshSettingsSections,
  );
  return container;
}

ThemeData _buildTheme(Brightness brightness) {
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  final baseTheme = tokens.toMaterialTheme();
  return baseTheme.copyWith(
    textTheme: baseTheme.textTheme.apply(
      fontFamily: 'Roboto',
      fontFamilyFallback: _kFallbackFamilies,
    ),
  );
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

/// Crops a phone `SettingsPage(initialSection: diagnostics)` directly onto the
/// `_ConnectionSummary` card area so multiple connection states can be compared
/// crisply inside a single 390×844 phone showcase without repeating the header.
Widget _croppedDiagnosticsCard({
  required ProviderContainer container,
  required double height,
  double topCrop = 58,
}) {
  return SizedBox(
    height: height,
    child: ClipRect(
      child: OverflowBox(
        alignment: Alignment.topCenter,
        minHeight: height + topCrop + 80,
        maxHeight: height + topCrop + 80,
        child: Transform.translate(
          offset: Offset(0, -topCrop),
          child: UncontrolledProviderScope(
            container: container,
            child: SettingsPage(
              initialSection: SettingsSection.diagnostics,
              onOpenWebUi: () {},
            ),
          ),
        ),
      ),
    ),
  );
}

Future<void> _pumpPhoneShowcase(
  WidgetTester tester, {
  required Brightness brightness,
  required GlobalKey boundaryKey,
  required bool darkAlertShowcase,
  bool disableAnimations = false,
}) async {
  const logicalSize = Size(390, 844);
  tester.view.devicePixelRatio = 2.0;
  tester.view.physicalSize = Size(logicalSize.width * 2.0, logicalSize.height * 2.0);
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });

  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  final theme = _buildTheme(brightness);

  final connectedHost = _remoteHost(
    id: 'studio-mac',
    name: 'StudioMac',
    online: true,
    bridged: true,
  );
  final directHost = _remoteHost(
    id: 'work-mac',
    name: 'WorkMac',
    online: true,
    bridged: false,
    directMode: true,
  );
  final needsAuthHost = _remoteHost(
    id: 'office-mac',
    name: 'OfficeMac',
    online: false,
    bridged: false,
    lastErrorCode: 'needs_auth',
    lastError: 'HTTP 401 unauthorized',
  );
  final errorHost = _remoteHost(
    id: 'lab-server',
    name: 'LabServer',
    online: false,
    bridged: false,
    lastErrorCode: 'unreachable',
    lastError: 'Connection refused',
  );

  final heroContainer = _makeConfiguredContainer(
    activeHost: darkAlertShowcase ? needsAuthHost : connectedHost,
    phase: darkAlertShowcase ? ConnectionPhase.needsAuth : ConnectionPhase.connected,
    caps: darkAlertShowcase
        ? null
        : _mockCapabilities(hostName: connectedHost.name),
  );
  addTearDown(heroContainer.dispose);

  final connectedDiagContainer = _makeConfiguredContainer(
    activeHost: connectedHost,
    phase: ConnectionPhase.connected,
    caps: _mockCapabilities(hostName: connectedHost.name),
  );
  addTearDown(connectedDiagContainer.dispose);

  final directDiagContainer = _makeConfiguredContainer(
    activeHost: directHost,
    phase: ConnectionPhase.connected,
    caps: _mockCapabilities(hostName: directHost.name, direct: true),
  );
  addTearDown(directDiagContainer.dispose);

  final errorDiagContainer = _makeConfiguredContainer(
    activeHost: errorHost,
    phase: ConnectionPhase.error,
    caps: null,
  );
  addTearDown(errorDiagContainer.dispose);

  final pairingContainer = _makeConfiguredContainer(
    activeHost: connectedHost,
    phase: ConnectionPhase.connected,
    caps: _mockCapabilities(hostName: connectedHost.name),
    holdStage: darkAlertShowcase
        ? PairingStage.openingSession
        : PairingStage.authorizing,
  );
  addTearDown(() {
    (pairingContainer.read(appProvider.notifier) as _PairingStagingController)
        .releaseAll();
    pairingContainer.dispose();
  });

  final Widget stageBody = darkAlertShowcase
      ? Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 1. Settings Home Hero Card (NeedsAuth amber semantic state)
            SizedBox(
              height: 204,
              child: ClipRect(
                child: OverflowBox(
                  alignment: Alignment.topCenter,
                  minHeight: 420,
                  maxHeight: 420,
                  child: Transform.translate(
                    offset: const Offset(0, -108),
                    child: UncontrolledProviderScope(
                      container: heroContainer,
                      child: SettingsPage(onOpenWebUi: () {}),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 6),
            // 2. _ConnectionSummary — Direct mode (blue semantic capsule)
            _croppedDiagnosticsCard(
              container: directDiagContainer,
              height: 152,
              topCrop: 60,
            ),
            const SizedBox(height: 4),
            // 3. _ConnectionSummary — Error / Alert state (red semantic capsule)
            _croppedDiagnosticsCard(
              container: errorDiagContainer,
              height: 108,
              topCrop: 60,
            ),
            // 4. RemoteHostConnectCard — 3-stage pairing stepper (openingSession)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 10),
              child: UncontrolledProviderScope(
                container: pairingContainer,
                child: const RemoteHostConnectCard(
                  autoScanLan: false,
                  showHeader: true,
                  initialInput: 'http://192.168.1.42:3081/?token=demo&name=StudioMac',
                ),
              ),
            ),
          ],
        )
      : Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 1. Settings Home Hero Card (Connected Enhanced green semantic state)
            SizedBox(
              height: 248,
              child: ClipRect(
                child: OverflowBox(
                  alignment: Alignment.topCenter,
                  minHeight: 480,
                  maxHeight: 480,
                  child: Transform.translate(
                    offset: const Offset(0, -56),
                    child: UncontrolledProviderScope(
                      container: heroContainer,
                      child: SettingsPage(onOpenWebUi: () {}),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 6),
            // 2. _ConnectionSummary — Connected 3-column KPI glass card
            _croppedDiagnosticsCard(
              container: connectedDiagContainer,
              height: 222,
              topCrop: 60,
            ),
            // 3. RemoteHostConnectCard — 3-stage pairing stepper (authorizing)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: UncontrolledProviderScope(
                container: pairingContainer,
                child: const RemoteHostConnectCard(
                  autoScanLan: false,
                  showHeader: true,
                  initialInput: 'http://192.168.1.42:3081/?token=demo&name=StudioMac',
                ),
              ),
            ),
          ],
        );

  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: theme,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          disableAnimations: disableAnimations,
        ),
        child: child!,
      ),
      home: DefaultTextStyle.merge(
        style: const TextStyle(fontFamilyFallback: _kFallbackFamilies),
        child: GrassBagGlassTierScope(
          tier: GrassBagGlassTier.frosted,
          child: RepaintBoundary(
            key: boundaryKey,
            child: Scaffold(
              backgroundColor: tokens.bgSolid,
              body: Stack(
                fit: StackFit.expand,
                children: [
                  const Positioned.fill(child: GrassBagCanvasBackground()),
                  SingleChildScrollView(
                    physics: const NeverScrollableScrollPhysics(),
                    child: stageBody,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );

  await tester.pump(const Duration(milliseconds: 180));
  await tester.pump(const Duration(milliseconds: 180));

  // Trigger the in-place 3-stage pairing stepper (`pair-connect-submit-btn`).
  final connectBtn = find.byKey(const ValueKey('pair-connect-submit-btn'));
  expect(connectBtn, findsOneWidget);
  await tester.tap(connectBtn, warnIfMissed: false);
  await tester.pump(const Duration(milliseconds: 220));
  await tester.pump(const Duration(milliseconds: 220));
}

Future<void> _pumpIpadSplitShowcase(
  WidgetTester tester, {
  required GlobalKey boundaryKey,
}) async {
  const logicalSize = Size(1180, 820);
  tester.view.devicePixelRatio = 2.0;
  tester.view.physicalSize = Size(logicalSize.width * 2.0, logicalSize.height * 2.0);
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });

  final connectedHost = _remoteHost(
    id: 'studio-mac',
    name: 'StudioMac',
    online: true,
    bridged: true,
  );
  final container = _makeConfiguredContainer(
    activeHost: connectedHost,
    phase: ConnectionPhase.connected,
    caps: _mockCapabilities(hostName: connectedHost.name),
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
  addTearDown(container.dispose);

  final theme = _buildTheme(Brightness.dark);

  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: theme,
        home: DefaultTextStyle.merge(
          style: const TextStyle(fontFamilyFallback: _kFallbackFamilies),
          child: GrassBagGlassTierScope(
            tier: GrassBagGlassTier.frosted,
            child: RepaintBoundary(
              key: boundaryKey,
              child: SettingsPage(
                initialSection: SettingsSection.diagnostics,
                onOpenWebUi: () {},
              ),
            ),
          ),
        ),
      ),
    ),
  );

  await tester.pump(const Duration(milliseconds: 220));
  await tester.pump(const Duration(milliseconds: 220));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final captureDir = Platform.environment['GB_U2_CAPTURE_DIR']?.trim() ?? '';
  final captureStage = Platform.environment['GB_U2_CAPTURE_STAGE']?.trim() ?? '';
  final verifyUpgradedUi = captureStage != 'before';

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
    'U2 settings hero, KPI summary, and 3-stage pairing golden capture & invariants',
    (tester) async {
      if (captureDir.isNotEmpty) {
        await tester.runAsync(_loadRealMacOsFontsIfPresent);
      }

      // 1. Phone Light (390×844 @2x)
      final phoneLightKey = GlobalKey();
      await _pumpPhoneShowcase(
        tester,
        brightness: Brightness.light,
        boundaryKey: phoneLightKey,
        darkAlertShowcase: false,
      );
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('settings-hero-account-row')), findsOneWidget);
      expect(find.byKey(const ValueKey('settings-hero-host-pill')), findsOneWidget);
      expect(find.byKey(const ValueKey('connection-summary')), findsOneWidget);
      expect(find.byKey(const ValueKey('pair-progress-card')), findsOneWidget);
      expect(find.text('正在连接'), findsOneWidget);
      expect(find.text('正在授权'), findsOneWidget);
      expect(find.text('正在打开会话'), findsOneWidget);
      if (verifyUpgradedUi) {
        expect(find.byKey(const ValueKey('settings-hero-avatar-badge')), findsOneWidget);
        expect(find.byKey(const ValueKey('settings-hero-status-capsule')), findsOneWidget);
        expect(find.byKey(const ValueKey('connection-summary-status-pill')), findsOneWidget);
        expect(find.byKey(const ValueKey('connection-summary-kpi-grid')), findsOneWidget);
        expect(find.byKey(const ValueKey('connection-summary-kpi-version')), findsOneWidget);
        expect(find.byKey(const ValueKey('connection-summary-kpi-endpoints')), findsOneWidget);
        expect(find.byKey(const ValueKey('connection-summary-kpi-modules')), findsOneWidget);
        expect(find.byKey(const ValueKey('pair-stepper-track')), findsOneWidget);
      }
      if (captureDir.isNotEmpty) {
        await _captureBoundaryPng(
          tester,
          phoneLightKey,
          '$captureDir/phone_light.png',
        );
      }

      // 2. Phone Dark (390×844 @2x): NeedsAuth Hero + Direct & Error Summary + Stepper
      final phoneDarkKey = GlobalKey();
      await _pumpPhoneShowcase(
        tester,
        brightness: Brightness.dark,
        boundaryKey: phoneDarkKey,
        darkAlertShowcase: true,
      );
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('settings-hero-host-pill')), findsOneWidget);
      expect(find.byKey(const ValueKey('connection-summary')), findsNWidgets(2));
      expect(find.byKey(const ValueKey('pair-progress-card')), findsOneWidget);
      if (verifyUpgradedUi) {
        expect(find.byKey(const ValueKey('connection-summary-status-pill')), findsNWidgets(2));
        expect(find.byKey(const ValueKey('pair-stepper-track')), findsOneWidget);
      }
      if (captureDir.isNotEmpty) {
        await _captureBoundaryPng(
          tester,
          phoneDarkKey,
          '$captureDir/phone_dark.png',
        );
      }

      // 3. iPad Split Dark (1180×820 @2x): Full Settings Split-View
      final ipadDarkKey = GlobalKey();
      await _pumpIpadSplitShowcase(
        tester,
        boundaryKey: ipadDarkKey,
      );
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('settings-hero-account-row')), findsOneWidget);
      expect(find.byKey(const ValueKey('settings-hero-host-pill')), findsOneWidget);
      expect(find.byKey(const ValueKey('connection-summary')), findsOneWidget);
      if (verifyUpgradedUi) {
        expect(find.byKey(const ValueKey('settings-split-selected-rail')), findsOneWidget);
        expect(find.byKey(const ValueKey('connection-summary-kpi-grid')), findsOneWidget);
      }
      if (captureDir.isNotEmpty) {
        await _captureBoundaryPng(
          tester,
          ipadDarkKey,
          '$captureDir/ipad_split_dark.png',
        );
      }

      // 4. Verify reduceMotion renders the 3-stage pairing stepper cleanly with zero exception.
      if (verifyUpgradedUi) {
        final reduceMotionKey = GlobalKey();
        await _pumpPhoneShowcase(
          tester,
          brightness: Brightness.light,
          boundaryKey: reduceMotionKey,
          darkAlertShowcase: false,
          disableAnimations: true,
        );
        expect(tester.takeException(), isNull);
        expect(find.byKey(const ValueKey('pair-stepper-track')), findsOneWidget);
      }
    },
  );
}
