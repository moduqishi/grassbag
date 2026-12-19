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
import 'package:gbridge_client/gbridge_client.dart' show NormalizedTurn;
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/turn_process_widget.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/shell/grassbag_shell.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

bool _fontsLoaded = false;

Future<void> _loadRealFontsForScreenshots() async {
  if (_fontsLoaded) return;
  _fontsLoaded = true;

  Future<void> loadFamily(String family, List<String> paths) async {
    final loader = FontLoader(family);
    var added = false;
    for (final p in paths) {
      final f = File(p);
      if (f.existsSync()) {
        try {
          final bytes = await f.readAsBytes();
          loader.addFont(Future.value(ByteData.sublistView(bytes)));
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

  await loadFamily('SFPro', ['/System/Library/Fonts/SFNS.ttf']);
  await loadFamily('HiraginoSansGB', ['/System/Library/Fonts/Hiragino Sans GB.ttc']);
  await loadFamily('ArialUnicode', ['/System/Library/Fonts/Supplemental/Arial Unicode.ttf']);
  await loadFamily('FlutterTest', ['/System/Library/Fonts/Hiragino Sans GB.ttc']);
  await loadFamily('Roboto', ['/System/Library/Fonts/Hiragino Sans GB.ttc']);
  await loadFamily('.AppleSystemUIFont', ['/System/Library/Fonts/SFNS.ttf']);
  await loadFamily('CupertinoSystemText', ['/System/Library/Fonts/SFNS.ttf']);
  await loadFamily('CupertinoSystemDisplay', ['/System/Library/Fonts/SFNS.ttf']);
  await loadFamily('SFMono', ['/System/Library/Fonts/SFNSMono.ttf']);
  await loadFamily('monospace', ['/System/Library/Fonts/SFNSMono.ttf']);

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
                await loadFamily('packages/cupertino_icons/CupertinoIcons', [ttf.path]);
                await loadFamily('CupertinoIcons', [ttf.path]);
              }
            }
            break;
          }
        }
      }
    } catch (_) {}
  }

  final materialCandidates = <String>[
    if (Platform.environment['FLUTTER_ROOT'] != null)
      '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
    '/Users/cake/flutter/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
  ];
  for (final p in materialCandidates) {
    if (File(p).existsSync()) {
      await loadFamily('MaterialIcons', [p]);
      break;
    }
  }
}

void _configurePhoneViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1.0;
  tester.view.viewPadding = const FakeViewPadding(top: 44, bottom: 34);
  tester.view.padding = const FakeViewPadding(top: 44, bottom: 34);
  tester.view.viewInsets = FakeViewPadding.zero;
  addTearDown(tester.view.reset);
}

Widget _wrapTestApp(
  Widget home, {
  required ProviderContainer container,
  required GlobalKey boundaryKey,
  Brightness brightness = Brightness.light,
  bool disableAnimations = false,
}) {
  final captureRealFonts = (Platform.environment['GB_SCREENSHOT_DIR'] ?? '').isNotEmpty;
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  final baseTheme = tokens.toMaterialTheme();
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
        )
      : baseTheme;
  return UncontrolledProviderScope(
    container: container,
    child: RepaintBoundary(
      key: boundaryKey,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: theme,
        builder: (context, child) {
          Widget body = GlassAccessibilityScope(
            child: GrassBagGlassTierScope(
              tier: GrassBagGlassTier.frosted,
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
          if (disableAnimations) {
            body = MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: body,
            );
          }
          return body;
        },
        home: home,
      ),
    ),
  );
}

GrassBagAppState _seedColdLoadingState(GrassBagAppState base) {
  final now = DateTime(2026, 12, 19, 5, 35).millisecondsSinceEpoch;
  const host = ManagedHost(
    id: 'host-mac-studio',
    isLocal: false,
    name: 'Mac Studio',
    address: 'https://mac-studio.local:8767',
    latency: '14ms',
    online: true,
    bridged: true,
    token: 'test-token',
  );
  const wsMain = WorkspaceItem(
    id: 'ws-main',
    name: 'grassbag',
    path: '/Users/cake/projects/grassbag',
    branch: 'main',
    explicit: true,
    sessionCount: 1,
  );
  const modelEntry = ModelCatalogEntry(
    id: 'claude-sonnet-4',
    name: 'Claude Sonnet 4',
    providerId: 'anthropic',
    providerName: 'Anthropic',
    efforts: [ModelEffortOption(id: 'high', name: 'High')],
    defaultEffort: 'high',
    contextWindow: 200000,
  );
  const modelGroup = ModelCatalogGroup(
    id: 'anthropic',
    name: 'Anthropic',
    routable: true,
    models: [modelEntry],
  );
  final session = ChatSessionItem(
    id: 'sess-loading-1',
    title: '加载态视觉优化',
    group: '今天',
    workspaceId: wsMain.id,
    workspaceName: wsMain.name,
    cwd: wsMain.path,
    updatedAt: now - 60 * 1000,
  );
  return base.copyWith(
    glassTier: GrassBagGlassTier.frosted,
    activeHostId: host.id,
    hosts: [base.localHost, host],
    connectionPhase: ConnectionPhase.connected,
    hydratingDomains: false,
    loadingSessions: false,
    loadingSession: true,
    workspaces: const [wsMain],
    activeWorkspace: wsMain.id,
    modelGroups: const [modelGroup],
    activeModelId: modelEntry.id,
    activeModelProvider: modelGroup.id,
    modelShort: 'Claude Sonnet 4',
    modelEffortId: 'high',
    modelEffort: '深度',
    sessions: [session],
    activeSessionId: session.id,
    turns: const [],
    sessionGroupMode: SessionGroupMode.workspace,
    tipIndex: 0,
  );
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
    await file.writeAsBytes(data.buffer.asUint8List(), flush: true);
  });
}

class _StalledImageHttpOverrides extends HttpOverrides {
  final List<StreamController<List<int>>> _controllers = [];

  void dispose() {
    for (final c in _controllers) {
      if (!c.isClosed) {
        c.close();
      }
    }
    _controllers.clear();
  }

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    return _StalledHttpClient(_controllers);
  }
}

class _StalledHttpClient implements HttpClient {
  _StalledHttpClient(this._controllers);
  final List<StreamController<List<int>>> _controllers;

  @override
  bool autoUncompress = true;
  @override
  Duration? connectionTimeout;
  @override
  Duration idleTimeout = const Duration(seconds: 15);
  @override
  int? maxConnectionsPerHost;
  @override
  String? userAgent;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    return _StalledHttpClientRequest(url, _controllers);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _StalledHttpClientRequest implements HttpClientRequest {
  _StalledHttpClientRequest(this.uri, this._controllers);
  @override
  final Uri uri;
  final List<StreamController<List<int>>> _controllers;
  @override
  final HttpHeaders headers = _NoopHttpHeaders();
  @override
  bool followRedirects = true;
  @override
  int maxRedirects = 5;
  @override
  bool persistentConnection = true;
  @override
  int contentLength = 0;

  @override
  Future<HttpClientResponse> close() async {
    final isProgress = uri.path.contains('progress');
    final controller = StreamController<List<int>>();
    _controllers.add(controller);
    // Emit partial bytes after listener attaches so Image.network enters loadingBuilder.
    scheduleMicrotask(() {
      if (controller.isClosed) return;
      if (isProgress) {
        controller.add(List<int>.filled(640, 0x42));
      } else {
        controller.add(const <int>[]);
      }
    });
    return _StalledHttpClientResponse(
      stream: controller.stream,
      contentLength: isProgress ? 1000 : -1,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _StalledHttpClientResponse extends Stream<List<int>> implements HttpClientResponse {
  _StalledHttpClientResponse({
    required this.stream,
    required this.contentLength,
  });

  final Stream<List<int>> stream;

  @override
  final int contentLength;

  @override
  int get statusCode => HttpStatus.ok;

  @override
  String get reasonPhrase => 'OK';

  @override
  HttpClientResponseCompressionState get compressionState =>
      HttpClientResponseCompressionState.notCompressed;

  @override
  HttpHeaders get headers => _NoopHttpHeaders();

  @override
  bool get isRedirect => false;

  @override
  bool get persistentConnection => false;

  @override
  List<RedirectInfo> get redirects => const [];

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    return stream.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _NoopHttpHeaders implements HttpHeaders {
  @override
  void add(String name, Object value, {bool preserveHeaderCase = false}) {}
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}
  @override
  void removeAll(String name) {}
  @override
  String? value(String name) => null;
  @override
  void forEach(void Function(String name, List<String> values) action) {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Widget _buildInlineImageScene({
  required Brightness brightness,
  required bool reduceMotion,
}) {
  final t = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  final mode = brightness == Brightness.dark ? 'dark' : 'light';
  final turn = NormalizedTurn(
    turnId: 'turn-img-placeholder-$mode',
    status: 'completed',
    userMessage: null,
    steps: const [],
    assistantText: [
      '以下是两张正在加载的内联图片占位示例（上：未知总大小，下：已知下载进度）：',
      '',
      '![UI 加载示例](https://example.com/r10-b2-indeterminate.png?mode=$mode)',
      '',
      '![进度加载示例](https://example.com/r10-b2-progress.png?mode=$mode)',
    ].join('\n'),
  );
  return Scaffold(
    backgroundColor: t.bgSolid,
    body: Stack(
      fit: StackFit.expand,
      children: [
        const Positioned.fill(child: GrassBagCanvasBackground()),
        SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 20, 16, 20),
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    brightness == Brightness.dark
                        ? '内联图片加载占位 · 深色模式'
                        : '内联图片加载占位 · 浅色模式',
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: t.text,
                    ),
                  ),
                  const SizedBox(height: 12),
                  TurnView(
                    turn: turn,
                    onOpenTerminal: () {},
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    ),
  );
}

void main() {
  final isBeforeCapture = (Platform.environment['GB_CAPTURE_BEFORE'] ?? '').isNotEmpty;
  final prefix = isBeforeCapture ? 'before' : 'after';

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    GrassBagController.disableAutoAppUpdateCheck = true;
    if ((Platform.environment['GB_SCREENSHOT_DIR'] ?? '').isNotEmpty) {
      await _loadRealFontsForScreenshots();
    }
  });

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
  });

  for (final brightness in [Brightness.light, Brightness.dark]) {
    final mode = brightness == Brightness.dark ? 'dark' : 'light';

    testWidgets('Chat cold loading skeleton ($mode) renders liquid glass shimmer sweep',
        (tester) async {
      _configurePhoneViewport(tester);
      final container = ProviderContainer();
      final ctrl = container.read(appProvider.notifier);
      ctrl.state = _seedColdLoadingState(container.read(appProvider));

      final boundaryKey = GlobalKey();
      await tester.pumpWidget(
        _wrapTestApp(
          const GrassBagShell(),
          container: container,
          boundaryKey: boundaryKey,
          brightness: brightness,
        ),
      );
      // Wait for stage transition and land mid-sweep so luminous shimmer glides across bubbles.
      await tester.pump(const Duration(milliseconds: 220));
      await tester.pump(const Duration(milliseconds: 560));

      expect(tester.takeException(), isNull);
      final stageFinder = find.byKey(const ValueKey('loading-chat-stage'));
      expect(stageFinder, findsOneWidget);

      if (!isBeforeCapture) {
        final spinnerFinder = find.descendant(
          of: stageFinder,
          matching: find.byType(GrassBagActivityIndicator),
        );
        expect(spinnerFinder, findsOneWidget);
        final spinner = tester.widget<GrassBagActivityIndicator>(spinnerFinder);
        expect(spinner.radius, 7.0);

        expect(
          find.descendant(of: stageFinder, matching: find.byType(AnimatedBuilder)),
          findsWidgets,
        );

        final containers = tester.widgetList<Container>(
          find.descendant(of: stageFinder, matching: find.byType(Container)),
        );
        int shimmerShapes = 0;
        int userBubbles = 0;
        int aiLines = 0;
        int tiltedSweeps = 0;
        for (final c in containers) {
          final dec = c.decoration;
          if (dec is ShapeDecoration && dec.gradient is LinearGradient) {
            shimmerShapes++;
            final g = dec.gradient! as LinearGradient;
            if (g.begin != Alignment.topCenter || g.end != Alignment.bottomCenter) {
              tiltedSweeps++;
              expect(g.colors.length, 5);
            }
            if (dec.shape is RoundedSuperellipseBorder) {
              final r = dec.shape as RoundedSuperellipseBorder;
              expect(r.side.width, greaterThan(0));
              if (c.constraints?.maxHeight == 40 || c.constraints?.maxHeight == 36) {
                userBubbles++;
              }
            } else if (dec.shape is StadiumBorder) {
              final s = dec.shape as StadiumBorder;
              expect(s.side.width, greaterThan(0));
              if (c.constraints?.maxHeight == 12.5) {
                aiLines++;
              }
            }
          }
        }
        expect(userBubbles, 2);
        expect(aiLines, 5);
        expect(shimmerShapes, greaterThanOrEqualTo(9));
        expect(tiltedSweeps, greaterThan(0));

        final semanticsWidget = tester.widget<Semantics>(
          find.descendant(
            of: stageFinder,
            matching: find.byWidgetPredicate(
              (w) => w is Semantics && w.properties.label == '正在加载对话历史',
            ),
          ),
        );
        expect(semanticsWidget.properties.liveRegion, isTrue);
      }

      await _maybeSaveScreenshot(tester, boundaryKey, '$prefix-chat-loading-$mode.png');

      // Clean unmount/dispose with zero active ticker leaks.
      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await tester.pump(const Duration(seconds: 1));
      expect(tester.takeException(), isNull);
    });

    testWidgets('Inline markdown image placeholder ($mode) uses calm solid fill1 surface',
        (tester) async {
      final overrides = _StalledImageHttpOverrides();
      addTearDown(overrides.dispose);

      await HttpOverrides.runZoned(() async {
        _configurePhoneViewport(tester);
        final container = ProviderContainer();
        final boundaryKey = GlobalKey();
        final t = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);

        await tester.pumpWidget(
          _wrapTestApp(
            _buildInlineImageScene(brightness: brightness, reduceMotion: false),
            container: container,
            boundaryKey: boundaryKey,
            brightness: brightness,
          ),
        );
        await tester.pump(const Duration(milliseconds: 200));
        await tester.pump(const Duration(milliseconds: 200));
        await tester.pump(const Duration(milliseconds: 200));

        expect(tester.takeException(), isNull);
        expect(find.text('加载图片中…'), findsOneWidget);
        expect(find.text('加载图片 64%'), findsOneWidget);

        if (!isBeforeCapture) {
          final allContainers = tester.widgetList<Container>(find.byType(Container));
          final placeholders = allContainers.where((c) {
            final constraints = c.constraints;
            return constraints != null &&
                constraints.minWidth == 248 &&
                constraints.minHeight == 144;
          }).toList();
          expect(placeholders.length, 2);
          for (final p in placeholders) {
            final dec = p.decoration;
            if (dec is BoxDecoration) {
              expect(dec.gradient, isNull);
              expect(dec.color, t.fill1);
            } else if (dec is ShapeDecoration) {
              expect(dec.gradient, isNull);
              expect(dec.color, t.fill1);
              expect(dec.shape, isA<RoundedSuperellipseBorder>());
              final shape = dec.shape as RoundedSuperellipseBorder;
              expect(shape.side.width, closeTo(0.55, 0.01));
            } else {
              fail('Unexpected placeholder decoration: $dec');
            }
          }
          expect(find.byType(GrassBagActivityIndicator), findsOneWidget);
          expect(find.byType(GrassBagGlassProgressRing), findsOneWidget);
          expect(find.byType(CircularProgressIndicator), findsNothing);
        }

        await _maybeSaveScreenshot(tester, boundaryKey, '$prefix-image-placeholder-$mode.png');

        await tester.pumpWidget(const SizedBox.shrink());
        container.dispose();
        await tester.pump(const Duration(milliseconds: 200));
      }, createHttpClient: overrides.createHttpClient);
    });
  }

  if (!isBeforeCapture) {
    testWidgets('Chat cold loading pauses shimmer and spinner when reduceMotion is enabled',
        (tester) async {
      _configurePhoneViewport(tester);
      final container = ProviderContainer();
      final ctrl = container.read(appProvider.notifier);
      ctrl.state = _seedColdLoadingState(container.read(appProvider));

      final boundaryKey = GlobalKey();
      await tester.pumpWidget(
        _wrapTestApp(
          const GrassBagShell(),
          container: container,
          boundaryKey: boundaryKey,
          brightness: Brightness.light,
          disableAnimations: true,
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));

      final stageFinder = find.byKey(const ValueKey('loading-chat-stage'));
      final cupertinoSpinner = tester.widget<CupertinoActivityIndicator>(
        find.descendant(
          of: stageFinder,
          matching: find.byType(CupertinoActivityIndicator),
        ),
      );
      expect(cupertinoSpinner.animating, isFalse);

      // Verify static calm glass gradient (no active tilted sweep wave).
      final containers = tester.widgetList<Container>(
        find.descendant(of: stageFinder, matching: find.byType(Container)),
      );
      for (final c in containers) {
        final dec = c.decoration;
        if (dec is ShapeDecoration && dec.gradient is LinearGradient) {
          final g = dec.gradient! as LinearGradient;
          expect(g.begin, Alignment.topCenter);
          expect(g.end, Alignment.bottomCenter);
        }
      }

      // Switching away from loading state disposes AnimationController cleanly.
      ctrl.state = ctrl.state.copyWith(loadingSession: false);
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const ValueKey('loading-chat-stage')), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await tester.pump(const Duration(seconds: 1));
      expect(tester.takeException(), isNull);
    });

    testWidgets('Inline markdown image placeholder pauses spinner when reduceMotion is enabled',
        (tester) async {
      final overrides = _StalledImageHttpOverrides();
      addTearDown(overrides.dispose);

      await HttpOverrides.runZoned(() async {
        _configurePhoneViewport(tester);
        final container = ProviderContainer();
        final boundaryKey = GlobalKey();

        await tester.pumpWidget(
          _wrapTestApp(
            _buildInlineImageScene(brightness: Brightness.dark, reduceMotion: true),
            container: container,
            boundaryKey: boundaryKey,
            brightness: Brightness.dark,
            disableAnimations: true,
          ),
        );
        await tester.pump(const Duration(milliseconds: 200));
        await tester.pump(const Duration(milliseconds: 200));

        final cupertinoSpinner = tester.widget<CupertinoActivityIndicator>(
          find.byType(CupertinoActivityIndicator),
        );
        expect(cupertinoSpinner.animating, isFalse);

        await tester.pumpWidget(const SizedBox.shrink());
        container.dispose();
        await tester.pump(const Duration(milliseconds: 200));
      }, createHttpClient: overrides.createHttpClient);
    });
  }
}
