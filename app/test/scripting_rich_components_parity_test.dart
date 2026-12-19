import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui_adapter/gb_rich_components.dart';
import 'package:grassbag/ui_adapter/scripting_modern_components.dart';

bool _fontsLoaded = false;

Future<void> _loadRealFontsIfCapturing() async {
  if (_fontsLoaded) return;
  if ((Platform.environment['P3B_CAPTURE_PATH'] ?? '').isEmpty) return;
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

  await tryLoad('HiraginoSansGB', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
  ]);
  await tryLoad('SFPro', ['/System/Library/Fonts/SFNS.ttf']);
  final home = Platform.environment['HOME'] ?? '';
  final pubCache = Directory('$home/.pub-cache/hosted/pub.dev');
  if (pubCache.existsSync()) {
    for (final entry in pubCache.listSync()) {
      if (entry is Directory && entry.path.contains('cupertino_icons-')) {
        final ttf = File('${entry.path}/assets/CupertinoIcons.ttf');
        if (ttf.existsSync()) {
          final loader = FontLoader('packages/cupertino_icons/CupertinoIcons');
          final bytes = await ttf.readAsBytes();
          loader.addFont(Future.value(ByteData.sublistView(bytes)));
          await loader.load();
          break;
        }
      }
    }
  }
}

Widget _wrapTestApp(Widget child, {bool isDark = false}) {
  final tokens = GrassBagTokens.resolve(
    GrassBagAccent.teal,
    isDark ? Brightness.dark : Brightness.light,
  );
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: tokens.toMaterialTheme(),
    home: Scaffold(
      backgroundColor: tokens.bgTop,
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: SizedBox(width: 360, child: child),
        ),
      ),
    ),
  );
}

void main() {
  group('Chart (GbMiniChartView Swift Charts parity)', () {
    testWidgets('renders multi-mark composition, legend, custom axes and scales',
        (tester) async {
      await tester.pumpWidget(
        _wrapTestApp(
          GbMiniChartView(
            title: '营收与转化趋势',
            kind: 'composed',
            height: 200,
            chartLegend: GbChartLegendPosition.top,
            chartForegroundStyleScale: const {
              '收入': Color(0xFF007AFF),
              '预测': Color(0xFF34C759),
              '峰值': Color(0xFFFF9500),
            },
            chartYScale: const GbChartScaleDomain(min: 0, max: 120),
            chartXAxis: GbChartAxisConfig(
              labelFormatter: (l) => 'Q-$l',
            ),
            chartYAxis: GbChartAxisConfig(
              tickCount: 4,
              valueFormatter: (v) => '¥${v.round()}k',
            ),
            rules: const [
              GbChartRuleMark(y: 80, label: '目标线', dashed: true),
            ],
            data: const [
              GbChartDatum(label: '1', value: 45, series: '收入', markType: GbChartMarkType.bar),
              GbChartDatum(label: '2', value: 72, series: '收入', markType: GbChartMarkType.bar),
              GbChartDatum(label: '3', value: 95, series: '收入', markType: GbChartMarkType.bar),
              GbChartDatum(label: '1', value: 50, series: '预测', markType: GbChartMarkType.area),
              GbChartDatum(label: '2', value: 78, series: '预测', markType: GbChartMarkType.area),
              GbChartDatum(label: '3', value: 102, series: '预测', markType: GbChartMarkType.area),
              GbChartDatum(label: '1', value: 48, series: '峰值', markType: GbChartMarkType.point),
              GbChartDatum(label: '2', value: 82, series: '峰值', markType: GbChartMarkType.point),
              GbChartDatum(label: '3', value: 108, series: '峰值', markType: GbChartMarkType.point),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('营收与转化趋势'), findsOneWidget);
      expect(find.byKey(const ValueKey('gb-chart-legend')), findsOneWidget);
      expect(find.text('收入'), findsOneWidget);
      expect(find.text('预测'), findsOneWidget);
      expect(find.text('峰值'), findsOneWidget);
      expect(find.text('Q-1'), findsOneWidget);
      expect(find.text('Q-3'), findsOneWidget);
    });

    testWidgets('hides X axis when chartXAxis.visible is false and supports bottom legend',
        (tester) async {
      await tester.pumpWidget(
        _wrapTestApp(
          const GbMiniChartView(
            kind: 'line',
            chartXAxis: GbChartAxisConfig.hidden,
            chartYAxis: GbChartAxisConfig.hidden,
            chartLegend: GbChartLegendPosition.bottom,
            data: [
              GbChartDatum(label: 'Mon', value: 12, series: 'CPU'),
              GbChartDatum(label: 'Tue', value: 34, series: 'CPU'),
              GbChartDatum(label: 'Wed', value: 28, series: 'CPU'),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('gb-chart-x-axis')), findsNothing);
      expect(find.byKey(const ValueKey('gb-chart-legend')), findsOneWidget);
      expect(find.text('CPU'), findsOneWidget);
    });

    testWidgets('interactive touch crosshair selects nearest datum, renders tooltip and fires callbacks',
        (tester) async {
      int? selectedIdx;
      String? selectedX;
      GbChartSelection? overlaySel;

      await tester.pumpWidget(
        _wrapTestApp(
          GbMiniChartView(
            title: '实时延迟',
            kind: 'area',
            height: 180,
            onSelect: (idx, _) => selectedIdx = idx,
            chartXSelection: (x) => selectedX = x,
            chartOverlay: (_, sel) {
              overlaySel = sel;
              if (sel == null) return const SizedBox.shrink();
              return Align(
                alignment: Alignment.bottomRight,
                child: Text(
                  'overlay:${sel.xLabel}',
                  key: const ValueKey('custom-chart-overlay'),
                ),
              );
            },
            data: const [
              GbChartDatum(label: '10:00', value: 22),
              GbChartDatum(label: '10:05', value: 48),
              GbChartDatum(label: '10:10', value: 36),
              GbChartDatum(label: '10:15', value: 64),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();

      final surface = find.byKey(const ValueKey('gb-chart-interactive-surface'));
      expect(surface, findsOneWidget);

      final rect = tester.getRect(surface);
      final gesture = await tester.startGesture(Offset(rect.left + rect.width * 0.65, rect.center.dy));
      await tester.pump();
      await gesture.moveTo(Offset(rect.left + rect.width * 0.85, rect.center.dy));
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();

      expect(selectedIdx, isNotNull);
      expect(selectedX, isNotNull);
      expect(overlaySel, isNotNull);
      expect(find.byKey(const ValueKey('gb-chart-crosshair-tooltip')), findsOneWidget);
      expect(find.byKey(const ValueKey('custom-chart-overlay')), findsOneWidget);
    });

    testWidgets('renders SectorMark donut chart and selects slice via legend tap',
        (tester) async {
      String? picked;
      await tester.pumpWidget(
        _wrapTestApp(
          GbMiniChartView(
            kind: 'sector',
            innerRadiusRatio: 0.58,
            angularInset: 2.0,
            chartXSelection: (x) => picked = x,
            data: const [
              GbChartDatum(label: 'iOS', value: 52),
              GbChartDatum(label: 'macOS', value: 31),
              GbChartDatum(label: 'Web', value: 17),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('100'), findsOneWidget);
      await tester.tap(find.text('macOS'));
      await tester.pumpAndSettle();

      expect(picked, 'macOS');
      expect(find.text('31'), findsWidgets);
    });
  });

  group('Canvas & TimelineCanvas (GbCanvasView / GbTimelineCanvasView)', () {
    testWidgets('executes full 2D Canvas instruction set without errors',
        (tester) async {
      final commands = <Map<String, dynamic>>[
        {
          'op': 'createLinearGradient',
          'id': 'bgGrad',
          'x0': 0,
          'y0': 0,
          'x1': 320,
          'y1': 180,
          'stops': [
            {'offset': 0.0, 'color': '#0A84FF'},
            {'offset': 1.0, 'color': '#5E5CE6'},
          ],
        },
        {
          'op': 'createRadialGradient',
          'id': 'glowGrad',
          'x0': 160,
          'y0': 90,
          'r0': 4,
          'x1': 160,
          'y1': 90,
          'r1': 65,
        },
        {'op': 'addColorStop', 'id': 'glowGrad', 'offset': 0.0, 'color': '#FFFFFF'},
        {'op': 'addColorStop', 'id': 'glowGrad', 'offset': 1.0, 'color': 'transparent'},
        {'op': 'fillStyle', 'value': 'bgGrad'},
        {'op': 'fillRect', 'x': 0, 'y': 0, 'w': 320, 'h': 180},
        {'op': 'clearRect', 'x': 8, 'y': 8, 'w': 20, 'h': 12},
        {'op': 'save'},
        {'op': 'beginPath'},
        {'op': 'roundRect', 'x': 16, 'y': 16, 'w': 288, 'h': 148, 'radius': 18},
        {'op': 'clip'},
        {'op': 'globalAlpha', 'value': 0.85},
        {'op': 'fillStyle', 'value': 'glowGrad'},
        {'op': 'fillRect', 'x': 95, 'y': 25, 'w': 130, 'h': 130},
        {'op': 'translate', 'x': 160, 'y': 90},
        {'op': 'rotate', 'angle': math.pi / 12},
        {'op': 'scale', 'x': 1.02, 'y': 1.02},
        {'op': 'shadowBlur', 'value': 8},
        {'op': 'shadowColor', 'value': 'rgba(0, 0, 0, 0.35)'},
        {'op': 'shadowOffsetX', 'value': 2},
        {'op': 'shadowOffsetY', 'value': 3},
        {'op': 'lineCap', 'value': 'round'},
        {'op': 'lineJoin', 'value': 'round'},
        {'op': 'setLineDash', 'segments': [6, 4]},
        {'op': 'strokeStyle', 'value': '#FFFFFF'},
        {'op': 'lineWidth', 'value': 2.5},
        {'op': 'beginPath'},
        {'op': 'moveTo', 'x': -80, 'y': 20},
        {'op': 'quadraticCurveTo', 'cpx': -20, 'cpy': -50, 'x': 20, 'y': 0},
        {'op': 'bezierCurveTo', 'cp1x': 40, 'cp1y': 30, 'cp2x': 60, 'cp2y': -30, 'x': 80, 'y': -10},
        {'op': 'stroke'},
        {'op': 'beginPath'},
        {'op': 'arc', 'x': 0, 'y': 0, 'r': 24, 'startAngle': 0, 'endAngle': math.pi * 1.5},
        {'op': 'closePath'},
        {'op': 'fill', 'color': '#34C759'},
        {'op': 'restore'},
        {'op': 'strokeRect', 'x': 10, 'y': 10, 'w': 300, 'h': 160, 'color': '#FFFFFF', 'lineWidth': 1},
        {'op': 'font', 'value': 'bold 14px sans-serif'},
        {'op': 'textAlign', 'value': 'center'},
        {'op': 'textBaseline', 'value': 'middle'},
        {'op': 'fillText', 'text': 'Canvas 2D Parity', 'x': 160, 'y': 152, 'color': '#FFFFFF'},
        {'op': 'strokeText', 'text': '2D', 'x': 290, 'y': 30, 'color': '#FFCC00', 'lineWidth': 1.0},
      ];

      await tester.pumpWidget(
        _wrapTestApp(
          GbCanvasView(
            commands: commands,
            height: 180,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(GbCanvasView), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('GbTimelineCanvasView drives frames via Ticker, respects pause, and disposes cleanly',
        (tester) async {
      var frames = 0;
      Duration lastElapsed = Duration.zero;

      Widget buildTimeline(bool paused) => _wrapTestApp(
            GbTimelineCanvasView(
              fps: 30,
              paused: paused,
              height: 140,
              onFrame: (elapsed, count) {
                frames = count;
                lastElapsed = elapsed;
              },
              commandsBuilder: (size, elapsed, frameCount) {
                final angle = (elapsed.inMilliseconds / 1000.0) * math.pi;
                return [
                  {'op': 'fillRect', 'x': 0, 'y': 0, 'w': size.width, 'h': size.height, 'color': '#111827'},
                  {'op': 'save'},
                  {'op': 'translate', 'x': size.width / 2, 'y': size.height / 2},
                  {'op': 'rotate', 'angle': angle},
                  {'op': 'fillRect', 'x': -18, 'y': -18, 'w': 36, 'h': 36, 'color': '#0A84FF'},
                  {'op': 'restore'},
                ];
              },
            ),
          );

      await tester.pumpWidget(buildTimeline(false));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));

      expect(frames, greaterThanOrEqualTo(2));
      expect(lastElapsed, greaterThan(Duration.zero));

      // Pause stops advancing frames
      final framesBeforePause = frames;
      await tester.pumpWidget(buildTimeline(true));
      await tester.pump(const Duration(milliseconds: 120));
      expect(frames, equals(framesBeforePause));

      // Unmount strictly disposes Ticker without leaks
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.takeException(), isNull);
    });
  });

  group('Map (ScriptingMapView Web Mercator & overlays)', () {
    test('Web Mercator projection round-trips accurately and scales metersToPixels', () {
      const origin = ScriptingMapCoordinate(latitude: 37.7749, longitude: -122.4194);
      final norm = ScriptingMapCoordinate.latLonToNormalized(origin.latitude, origin.longitude);
      final roundTrip = ScriptingMapCoordinate.normalizedToLatLon(norm.dx, norm.dy);
      expect(roundTrip.latitude, closeTo(origin.latitude, 1e-5));
      expect(roundTrip.longitude, closeTo(origin.longitude, 1e-5));

      const viewport = Size(360, 240);
      final centerPx = ScriptingMapCoordinate.projectToCanvas(
        origin,
        center: origin,
        zoom: 13.0,
        size: viewport,
      );
      expect(centerPx.dx, closeTo(180.0, 1e-6));
      expect(centerPx.dy, closeTo(120.0, 1e-6));

      final r12 = ScriptingMapCoordinate.metersToPixels(500, origin.latitude, 12.0);
      final r13 = ScriptingMapCoordinate.metersToPixels(500, origin.latitude, 13.0);
      expect(r13, closeTo(r12 * 2.0, 1e-3));

      expect(ScriptingMapView.isAllowedTileTemplate('https://tile.example.com/{z}/{x}/{y}.png'), isTrue);
      expect(ScriptingMapView.isAllowedTileTemplate('http://insecure.example.com/{z}/{x}/{y}.png'), isFalse);
      expect(ScriptingMapView.isAllowedTileTemplate('javascript:alert(1)'), isFalse);
    });

    testWidgets('renders markers, annotations, polylines, circles and handles marker selection & zoom',
        (tester) async {
      ScriptingMapMarker? selectedMarker;
      ScriptingMapAnnotation? selectedAnn;

      const c1 = ScriptingMapCoordinate(latitude: 37.3346, longitude: -122.0090);
      const c2 = ScriptingMapCoordinate(latitude: 37.3382, longitude: -122.0040);

      await tester.pumpWidget(
        _wrapTestApp(
          ScriptingMapView(
            cameraPosition: const ScriptingMapCameraPosition(center: c1, zoom: 14.0),
            height: 240,
            tier: GrassBagGlassTier.solid,
            markers: const [
              ScriptingMapMarker(
                id: 'hq',
                coordinate: c1,
                title: 'Apple Park',
                subtitle: 'One Apple Park Way',
                color: Color(0xFF007AFF),
              ),
            ],
            annotations: [
              ScriptingMapAnnotation(
                id: 'cafe',
                coordinate: c2,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                  decoration: BoxDecoration(
                    color: const Color(0xFFFF9500),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: const Text('Cafe', style: TextStyle(fontSize: 10, color: Colors.white)),
                ),
              ),
            ],
            polylines: const [
              ScriptingMapPolyline(
                points: [c1, c2],
                color: Color(0xFF34C759),
                dashed: true,
              ),
            ],
            circles: const [
              ScriptingMapCircle(
                center: c1,
                radiusMeters: 450,
                strokeColor: Color(0xFF007AFF),
              ),
            ],
            onSelectMarker: (m) => selectedMarker = m,
            onSelectAnnotation: (a) => selectedAnn = a,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('scripting-map-interactive-viewer')), findsOneWidget);
      expect(find.byKey(const ValueKey('scripting-map-hud-badge')), findsOneWidget);
      expect(find.textContaining('Z14.0'), findsOneWidget);

      // Zoom in updates HUD zoom level
      await tester.tap(find.byKey(const ValueKey('scripting-map-zoom-in')));
      await tester.pumpAndSettle();
      expect(find.textContaining('Z15.0'), findsOneWidget);

      // Tap marker opens callout and fires callback
      await tester.tap(find.byKey(const ValueKey('scripting-map-marker-hq')));
      await tester.pumpAndSettle();
      expect(selectedMarker?.id, 'hq');
      expect(find.byKey(const ValueKey('scripting-map-callout')), findsOneWidget);
      expect(find.text('One Apple Park Way'), findsOneWidget);

      // Tap annotation fires callback
      await tester.tap(find.byKey(const ValueKey('scripting-map-annotation-cafe')));
      await tester.pumpAndSettle();
      expect(selectedAnn?.id, 'cafe');
    });
  });

  group('VideoPlayer (ScriptingVideoPlayerView playback controller)', () {
    test('formats durations and validates video URLs', () {
      expect(ScriptingVideoPlayerView.formatDuration(const Duration(seconds: 5)), '00:05');
      expect(ScriptingVideoPlayerView.formatDuration(const Duration(minutes: 2, seconds: 34)), '02:34');
      expect(ScriptingVideoPlayerView.formatDuration(const Duration(hours: 1, minutes: 3, seconds: 9)), '1:03:09');
      expect(ScriptingVideoPlayerView.isValidVideoUrl('https://cdn.example.com/demo.mp4'), isTrue);
      expect(ScriptingVideoPlayerView.isValidVideoUrl('http://cdn.example.com/demo.mp4'), isTrue);
      expect(ScriptingVideoPlayerView.isValidVideoUrl(''), isTrue);
      expect(ScriptingVideoPlayerView.isValidVideoUrl('javascript:alert(1)'), isFalse);
      expect(ScriptingVideoPlayerView.isValidVideoUrl('file:///etc/passwd'), isFalse);
    });

    testWidgets('drives play/pause, time updates, speed cycle, loop, fullscreen and end state',
        (tester) async {
      var played = 0;
      var paused = 0;
      var ended = 0;
      var timeUpdates = 0;
      bool? fullscreenState;

      await tester.pumpWidget(
        _wrapTestApp(
          ScriptingVideoPlayerView(
            url: 'https://cdn.example.com/keynote.mp4',
            title: 'WWDC Keynote Preview',
            subtitle: '1080p · 60fps',
            duration: const Duration(seconds: 2),
            tier: GrassBagGlassTier.solid,
            onPlay: () => played += 1,
            onPause: () => paused += 1,
            onEnded: () => ended += 1,
            onTimeUpdate: (_, __) => timeUpdates += 1,
            onFullscreenToggle: (fs) => fullscreenState = fs,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('WWDC Keynote Preview'), findsOneWidget);
      expect(find.text('IDLE'), findsOneWidget);
      expect(find.text('1x'), findsOneWidget);

      // Cycle playback rate: 1x -> 1.5x -> 2x
      await tester.tap(find.byKey(const ValueKey('scripting-video-rate-btn')));
      await tester.pump();
      expect(find.text('1.5x'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('scripting-video-rate-btn')));
      await tester.pump();
      expect(find.text('2x'), findsOneWidget);

      // Toggle fullscreen
      await tester.tap(find.byKey(const ValueKey('scripting-video-fullscreen-btn')));
      await tester.pump();
      expect(fullscreenState, isTrue);

      // Start playback
      await tester.tap(find.byKey(const ValueKey('scripting-video-play-btn')));
      await tester.pump();
      expect(played, 1);
      expect(find.text('PLAYING'), findsOneWidget);

      // Advance 500ms at 2x speed -> 1s elapsed
      await tester.pump(const Duration(milliseconds: 500));
      expect(timeUpdates, greaterThanOrEqualTo(2));

      // Pause
      await tester.tap(find.byKey(const ValueKey('scripting-video-play-btn')));
      await tester.pump();
      expect(paused, 1);
      expect(find.text('PAUSED'), findsOneWidget);

      // Resume until ended
      await tester.tap(find.byKey(const ValueKey('scripting-video-play-btn')));
      await tester.pump(const Duration(milliseconds: 1200));
      expect(ended, 1);
      expect(find.text('ENDED'), findsOneWidget);

      // Unmount cleanly (no pending timers)
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    testWidgets('rejects unsafe URL scheme and fires onError', (tester) async {
      String? errorMsg;
      await tester.pumpWidget(
        _wrapTestApp(
          ScriptingVideoPlayerView(
            url: 'javascript:alert(1)',
            tier: GrassBagGlassTier.solid,
            onError: (msg) => errorMsg = msg,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('ERROR'), findsOneWidget);
      expect(errorMsg, isNotNull);
    });
  });

  group('Visual Showcase (Light & Dark 2x parity board)', () {
    testWidgets('renders all 4 upgraded rich components in light and dark modes',
        (tester) async {
      await tester.runAsync(_loadRealFontsIfCapturing);
      final capturePath = Platform.environment['P3B_CAPTURE_PATH'] ?? '';
      final isCapturing = capturePath.isNotEmpty;

      tester.view.physicalSize = const Size(1280, 1060);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final boundaryKey = GlobalKey();
      const c1 = ScriptingMapCoordinate(latitude: 37.3346, longitude: -122.0090);
      const c2 = ScriptingMapCoordinate(latitude: 37.3385, longitude: -122.0032);
      const c3 = ScriptingMapCoordinate(latitude: 37.3318, longitude: -122.0020);

      Widget buildColumn({required bool isDark}) {
        final tokens = GrassBagTokens.resolve(
          GrassBagAccent.teal,
          isDark ? Brightness.dark : Brightness.light,
        );
        final baseTheme = tokens.toMaterialTheme();
        final theme = isCapturing
            ? baseTheme.copyWith(
                textTheme: baseTheme.textTheme.apply(
                  fontFamily: 'HiraginoSansGB',
                  fontFamilyFallback: const ['SFPro'],
                ),
              )
            : baseTheme;

        return Theme(
          data: theme,
          child: DefaultTextStyle.merge(
            style: TextStyle(
              fontFamily: isCapturing ? 'HiraginoSansGB' : null,
              fontFamilyFallback: isCapturing ? const ['SFPro'] : null,
            ),
            child: Container(
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                color: tokens.bgTop,
                borderRadius: BorderRadius.circular(24),
                border: Border.all(color: tokens.sep),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Icon(
                        isDark ? CupertinoIcons.moon_stars_fill : CupertinoIcons.sun_max_fill,
                        size: 16,
                        color: tokens.primary,
                      ),
                      const SizedBox(width: 8),
                      Text(
                        isDark
                            ? 'Phase 3-B 富组件深色模式 (Dark)'
                            : 'Phase 3-B 富组件浅色模式 (Light)',
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          color: tokens.text,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  // 1. Swift Charts multi-mark + crosshair
                  GbMiniChartView(
                    title: 'Swift Charts · 多系列组合与目标线',
                    kind: 'composed',
                    height: 175,
                    chartLegend: GbChartLegendPosition.top,
                    chartForegroundStyleScale: const {
                      '请求量': Color(0xFF007AFF),
                      '成功率': Color(0xFF34C759),
                      '峰值': Color(0xFFFF9500),
                    },
                    chartYScale: const GbChartScaleDomain(min: 0, max: 110),
                    chartYAxis: GbChartAxisConfig(
                      tickCount: 4,
                      valueFormatter: (v) => '${v.round()}%',
                    ),
                    rules: const [
                      GbChartRuleMark(y: 85, label: 'SLA 85%', dashed: true),
                    ],
                    data: const [
                      GbChartDatum(label: '周一', value: 58, series: '请求量', markType: GbChartMarkType.bar),
                      GbChartDatum(label: '周二', value: 76, series: '请求量', markType: GbChartMarkType.bar),
                      GbChartDatum(label: '周三', value: 64, series: '请求量', markType: GbChartMarkType.bar),
                      GbChartDatum(label: '周四', value: 92, series: '请求量', markType: GbChartMarkType.bar),
                      GbChartDatum(label: '周五', value: 84, series: '请求量', markType: GbChartMarkType.bar),
                      GbChartDatum(label: '周一', value: 72, series: '成功率', markType: GbChartMarkType.area),
                      GbChartDatum(label: '周二', value: 88, series: '成功率', markType: GbChartMarkType.area),
                      GbChartDatum(label: '周三', value: 82, series: '成功率', markType: GbChartMarkType.area),
                      GbChartDatum(label: '周四', value: 96, series: '成功率', markType: GbChartMarkType.area),
                      GbChartDatum(label: '周五', value: 94, series: '成功率', markType: GbChartMarkType.area),
                      GbChartDatum(label: '周四', value: 99, series: '峰值', markType: GbChartMarkType.point),
                    ],
                  ),
                  const SizedBox(height: 14),
                  // 2. Canvas 2D gradient + bezier + dash + shadow + text
                  GbCanvasView(
                    height: 138,
                    commands: [
                      {
                        'op': 'createLinearGradient',
                        'id': 'dialBg',
                        'x0': 0,
                        'y0': 0,
                        'x1': 560,
                        'y1': 138,
                        'stops': isDark
                            ? [
                                {'offset': 0.0, 'color': '#111A2E'},
                                {'offset': 1.0, 'color': '#1D2944'},
                              ]
                            : [
                                {'offset': 0.0, 'color': '#EEF5FF'},
                                {'offset': 1.0, 'color': '#E3ECFF'},
                              ],
                      },
                      {'op': 'fillStyle', 'value': 'dialBg'},
                      {'op': 'fillRect', 'x': 0, 'y': 0, 'w': 600, 'h': 138},
                      {'op': 'save'},
                      {'op': 'shadowBlur', 'value': 10},
                      {'op': 'shadowColor', 'value': 'rgba(0, 122, 255, 0.32)'},
                      {'op': 'shadowOffsetY', 'value': 3},
                      {'op': 'lineCap', 'value': 'round'},
                      {'op': 'lineWidth', 'value': 8},
                      {'op': 'strokeStyle', 'value': isDark ? '#2B3A57' : '#D0DEF5'},
                      {'op': 'beginPath'},
                      {'op': 'arc', 'x': 76, 'y': 72, 'r': 40, 'startAngle': math.pi * 0.78, 'endAngle': math.pi * 2.22},
                      {'op': 'stroke'},
                      {'op': 'strokeStyle', 'value': '#007AFF'},
                      {'op': 'beginPath'},
                      {'op': 'arc', 'x': 76, 'y': 72, 'r': 40, 'startAngle': math.pi * 0.78, 'endAngle': math.pi * 1.92},
                      {'op': 'stroke'},
                      {'op': 'restore'},
                      {'op': 'setLineDash', 'segments': [6, 4]},
                      {'op': 'strokeStyle', 'value': '#34C759'},
                      {'op': 'lineWidth', 'value': 2.5},
                      {'op': 'beginPath'},
                      {'op': 'moveTo', 'x': 150, 'y': 95},
                      {'op': 'bezierCurveTo', 'cp1x': 210, 'cp1y': 20, 'cp2x': 290, 'cp2y': 115, 'x': 370, 'y': 42},
                      {'op': 'bezierCurveTo', 'cp1x': 420, 'cp1y': 15, 'cp2x': 480, 'cp2y': 70, 'x': 530, 'y': 36},
                      {'op': 'stroke'},
                      {'op': 'font', 'value': 'bold 16px sans-serif'},
                      {'op': 'textAlign', 'value': 'center'},
                      {'op': 'textBaseline', 'value': 'middle'},
                      {'op': 'fillText', 'text': '78%', 'x': 76, 'y': 72, 'color': isDark ? '#FFFFFF' : '#0F172A'},
                      {'op': 'font', 'value': '600 12px sans-serif'},
                      {'op': 'textAlign', 'value': 'left'},
                      {'op': 'fillText', 'text': 'Canvas 2D · 渐变 / 贝塞尔 / 虚线 / 阴影', 'x': 150, 'y': 22, 'color': isDark ? '#CBD5E1' : '#334155'},
                    ],
                  ),
                  const SizedBox(height: 14),
                  // 3. Interactive Map with Marker, Annotation, Polyline, Circle
                  ScriptingMapView(
                    height: 195,
                    tier: GrassBagGlassTier.solid,
                    cameraPosition: const ScriptingMapCameraPosition(center: c1, zoom: 14.2),
                    selectedMarkerId: 'hq',
                    markers: const [
                      ScriptingMapMarker(
                        id: 'hq',
                        coordinate: c1,
                        title: 'Apple Park',
                        subtitle: 'Web Mercator · 轨迹与围栏',
                        color: Color(0xFF007AFF),
                      ),
                      ScriptingMapMarker(
                        id: 'stop2',
                        coordinate: c2,
                        title: 'Visitor Center',
                        icon: CupertinoIcons.star_fill,
                        color: Color(0xFFFF9500),
                      ),
                    ],
                    annotations: [
                      ScriptingMapAnnotation(
                        id: 'poi',
                        coordinate: c3,
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                          decoration: BoxDecoration(
                            color: const Color(0xFF34C759),
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: const Text(
                            'POI',
                            style: TextStyle(
                              fontSize: 9.5,
                              fontWeight: FontWeight.w700,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      ),
                    ],
                    polylines: const [
                      ScriptingMapPolyline(
                        points: [c1, c2, c3],
                        color: Color(0xFF34C759),
                        strokeWidth: 3.4,
                      ),
                    ],
                    circles: const [
                      ScriptingMapCircle(
                        center: c1,
                        radiusMeters: 380,
                        strokeColor: Color(0xFF007AFF),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  // 4. Interactive VideoPlayer controller shell
                  ScriptingVideoPlayerView(
                    url: 'https://cdn.example.com/scripting-demo.mp4',
                    title: 'AVPlayerView · 交互式播放控制壳',
                    subtitle: '4K HDR · 60fps · 1.5x',
                    aspectRatio: 16 / 7.2,
                    duration: const Duration(minutes: 3, seconds: 45),
                    initialPosition: const Duration(minutes: 1, seconds: 18),
                    initialPlaybackRate: 1.5,
                    loop: true,
                    tier: GrassBagGlassTier.solid,
                  ),
                ],
              ),
            ),
          ),
        );
      }

      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          home: Scaffold(
            backgroundColor: const Color(0xFF0B0F17),
            body: RepaintBoundary(
              key: boundaryKey,
              child: Container(
                color: const Color(0xFF0B0F17),
                padding: const EdgeInsets.all(20),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: buildColumn(isDark: false)),
                    const SizedBox(width: 20),
                    Expanded(child: buildColumn(isDark: true)),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Trigger crosshair tooltip on both charts for showcase clarity
      final surfaces = find.byKey(const ValueKey('gb-chart-interactive-surface'));
      expect(surfaces, findsNWidgets(2));
      for (var i = 0; i < 2; i++) {
        final rect = tester.getRect(surfaces.at(i));
        await tester.tapAt(Offset(rect.left + rect.width * 0.72, rect.center.dy));
        await tester.pumpAndSettle();
      }

      expect(find.byKey(const ValueKey('gb-chart-crosshair-tooltip')), findsNWidgets(2));
      expect(find.byKey(const ValueKey('scripting-map-callout')), findsNWidgets(2));
      expect(find.byKey(const ValueKey('scripting-video-controls')), findsNWidgets(2));

      if (isCapturing) {
        await tester.runAsync(() async {
          final boundary =
              boundaryKey.currentContext!.findRenderObject() as RenderRepaintBoundary;
          final img = await boundary.toImage(pixelRatio: 2.0);
          final data = await img.toByteData(format: ui.ImageByteFormat.png);
          img.dispose();
          if (data != null) {
            await File(capturePath).writeAsBytes(data.buffer.asUint8List());
          }
        });
      }
    });
  });
}
