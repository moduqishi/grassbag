import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui_adapter/gb_rich_components.dart';
import 'package:grassbag/ui_adapter/mini_app_theme.dart';
import 'package:grassbag/ui_adapter/scripting_modern_components.dart';
import 'package:grassbag/ui_adapter/scripting_runtime.dart';
import 'package:grassbag/ui_adapter/scripting_widget_renderer.dart';

ScriptingEngine _createEngine() => ScriptingEngine(
      files: const {'index.tsx': ''},
      entryFile: 'index.tsx',
      hostBindingsBuilder: (_) => const {},
    );

Widget _wrapHost(Widget child) {
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);
  final theme = tokens.toMaterialTheme();
  final miniTheme = MiniAppThemeResolver.resolve(
    hostBrightness: Brightness.light,
    hostTokens: tokens,
    hostGlassTier: GrassBagGlassTier.solid,
  );
  return ProviderScope(
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: theme,
      home: MediaQuery(
        data: const MediaQueryData(size: Size(390, 844)),
        child: MiniAppThemeScope(
          theme: miniTheme,
          child: Scaffold(
            backgroundColor: tokens.bgGrouped,
            body: Center(child: child),
          ),
        ),
      ),
    ),
  );
}

void main() {
  group('R26-A2 Fix 1: _ScriptingTimelineViewState Ticker & NaN/Infinity safety',
      () {
    testWidgets(
        'toggling animation paused/minimumInterval/schedule never throws duplicate ticker error',
        (tester) async {
      final engine = _createEngine();
      Widget buildTimeline(Object? schedule) {
        final node = ScriptingVNode(
          tag: 'TimelineView',
          props: {'schedule': schedule},
          children: const [
            ScriptingVNode(tag: 'Text', children: ['TimelineTick']),
          ],
        );
        return _wrapHost(
          ScriptingVNodeRenderer(
            node: node,
            engine: engine,
            tier: GrassBagGlassTier.solid,
          ),
        );
      }

      await tester.pumpWidget(
        buildTimeline({'kind': 'animation', 'paused': false}),
      );
      await tester.pump(const Duration(milliseconds: 32));
      expect(find.text('TimelineTick'), findsOneWidget);

      // Pause then resume animation schedule repeatedly.
      await tester.pumpWidget(
        buildTimeline({'kind': 'animation', 'paused': true}),
      );
      await tester.pump(const Duration(milliseconds: 32));

      await tester.pumpWidget(
        buildTimeline({
          'kind': 'animation',
          'paused': false,
          'minimumInterval': 0.05,
        }),
      );
      await tester.pump(const Duration(milliseconds: 64));

      // Switch to periodic and back to animation.
      await tester.pumpWidget(
        buildTimeline({'kind': 'periodic', 'by': 0.25}),
      );
      await tester.pump(const Duration(milliseconds: 32));

      await tester.pumpWidget(
        buildTimeline({
          'kind': 'animation',
          'paused': false,
          'minimumInterval': 0.1,
        }),
      );
      await tester.pump(const Duration(milliseconds: 120));
      expect(tester.takeException(), isNull);

      // Clean unmount.
      await tester.pumpWidget(_wrapHost(const SizedBox.shrink()));
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'NaN, Infinity, negative, zero, and overflow intervals fall back safely',
        (tester) async {
      final engine = _createEngine();
      final badSchedules = <Object?>[
        {'kind': 'animation', 'minimumInterval': double.nan},
        {'kind': 'animation', 'minimumInterval': double.infinity},
        {'kind': 'animation', 'minimumInterval': double.negativeInfinity},
        {'kind': 'animation', 'minimumInterval': -5.0},
        {'kind': 'animation', 'minimumInterval': 1e308},
        {'kind': 'periodic', 'by': double.nan},
        {'kind': 'periodic', 'interval': double.infinity},
        {'kind': 'periodic', 'every': -10.0},
        {'kind': 'periodic', 'by': 1e308},
        double.nan,
        double.infinity,
        -1.0,
        0.0,
      ];

      for (final schedule in badSchedules) {
        final node = ScriptingVNode(
          tag: 'TimelineView',
          props: {'schedule': schedule},
          children: const [
            ScriptingVNode(tag: 'Text', children: ['SafeTick']),
          ],
        );
        await tester.pumpWidget(
          _wrapHost(
            ScriptingVNodeRenderer(
              node: node,
              engine: engine,
              tier: GrassBagGlassTier.solid,
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 32));
        expect(tester.takeException(), isNull,
            reason: 'Schedule $schedule should not throw');
        expect(find.text('SafeTick'), findsOneWidget);
      }

      await tester.pumpWidget(_wrapHost(const SizedBox.shrink()));
      await tester.pump();
      expect(tester.takeException(), isNull);
    });
  });

  group('R26-A2 Fix 2: _ScriptingImplicitAnimationBoxState CurvedAnimation lifecycle',
      () {
    testWidgets(
        'repeated curve updates and mid-flight unmount dispose cleanly without leaks',
        (tester) async {
      final engine = _createEngine();
      Widget buildAnimated(double opacity, String curve, int step) {
        final node = ScriptingVNode(
          tag: 'Text',
          props: {
            'opacity': opacity,
            'scaleEffect': 1.0 + step * 0.05,
            'animation': {
              'curve': curve,
              'duration': 0.2,
              'value': step,
            },
          },
          children: const ['AnimatedNode'],
        );
        return _wrapHost(
          ScriptingVNodeRenderer(
            node: node,
            engine: engine,
            tier: GrassBagGlassTier.solid,
          ),
        );
      }

      await tester.pumpWidget(buildAnimated(1.0, 'easeInOut', 0));
      await tester.pump();

      const curves = ['linear', 'easeIn', 'easeOut', 'easeInOut', 'spring'];
      for (var i = 1; i <= curves.length; i++) {
        await tester.pumpWidget(
          buildAnimated(i.isEven ? 1.0 : 0.4, curves[i - 1], i),
        );
        await tester.pump(const Duration(milliseconds: 50));
        expect(tester.takeException(), isNull);
      }

      // Unmount mid-animation to verify CurvedAnimation + AnimationController
      // dispose order never throws.
      await tester.pumpWidget(_wrapHost(const SizedBox.shrink()));
      await tester.pump();
      expect(tester.takeException(), isNull);
    });
  });

  group('R26-A2 Fix 3: Unified SSRF guard across Scripting renderer & rich components',
      () {
    test('isSafeScriptingNetworkUrl and isValidVideoUrl block private/loopback/metadata/non-http URLs',
        () {
      // Allowed public URLs
      expect(isSafeScriptingNetworkUrl('https://cdn.example.com/a.png'), isTrue);
      expect(isSafeScriptingNetworkUrl('http://images.example.org/p.jpg'), isTrue);
      expect(
        ScriptingVideoPlayerView.isValidVideoUrl('https://cdn.example.com/v.mp4'),
        isTrue,
      );
      expect(ScriptingVideoPlayerView.isValidVideoUrl(''), isTrue);
      expect(ScriptingVideoPlayerView.isValidVideoUrl(null), isTrue);

      const blockedUrls = <String>[
        'http://127.0.0.1/secret.png',
        'https://127.0.0.1:8443/admin',
        'http://localhost:3000/img.png',
        'http://sub.localhost/img.png',
        'http://[::1]/img.png',
        'http://2130706433/img.png',
        'http://0x7f000001/img.png',
        'http://10.0.0.1/internal.png',
        'http://172.16.0.1/internal.png',
        'http://192.168.1.100/internal.png',
        'http://169.254.169.254/latest/meta-data',
        'https://metadata.google.internal/computeMetadata/v1/',
        'http://service.local/icon.png',
        'https://user:pass@cdn.example.com/a.png',
        'file:///etc/passwd',
        'javascript:alert(1)',
        'ftp://example.com/pic.png',
        'data:image/png;base64,AAAA',
      ];

      for (final u in blockedUrls) {
        expect(isSafeScriptingNetworkUrl(u), isFalse,
            reason: 'Expected SSRF guard to block $u');
        expect(ScriptingVideoPlayerView.isValidVideoUrl(u), isFalse,
            reason: 'Expected isValidVideoUrl to block $u');
      }
    });

    testWidgets('Scripting <Image> blocks SSRF URLs and renders fallback without Image.network',
        (tester) async {
      final engine = _createEngine();
      for (final badUrl in const [
        'http://127.0.0.1:8080/secret.png',
        'http://localhost/secret.png',
        'http://169.254.169.254/latest/meta-data',
        'http://10.0.0.5/private.png',
        'HTTP://192.168.1.1/cam.jpg',
      ]) {
        final node = ScriptingVNode(
          tag: 'Image',
          props: {'url': badUrl, 'width': 120, 'height': 80},
        );
        await tester.pumpWidget(
          _wrapHost(
            ScriptingVNodeRenderer(
              node: node,
              engine: engine,
              tier: GrassBagGlassTier.solid,
            ),
          ),
        );
        await tester.pump();
        expect(find.byType(Image), findsNothing,
            reason: '<Image> should not mount Image.network for $badUrl');
        expect(find.byIcon(CupertinoIcons.photo), findsOneWidget);
      }
    });

    testWidgets('ScriptingMediaCard blocks SSRF imageUrl and falls back gracefully',
        (tester) async {
      await tester.pumpWidget(
        _wrapHost(
          const ScriptingMediaCard(
            title: 'Protected Media',
            subtitle: 'Internal URL must not load',
            imageUrl: 'http://192.168.1.20/cover.png',
            icon: CupertinoIcons.music_note,
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(Image), findsNothing);
      expect(find.text('Protected Media'), findsOneWidget);
    });

    testWidgets('ScriptingMapView blocks SSRF tileUrlTemplate without Image.network',
        (tester) async {
      await tester.pumpWidget(
        _wrapHost(
          const ScriptingMapView(
            region: ScriptingMapRegion(
              center: ScriptingMapCoordinate(
                latitude: 37.7749,
                longitude: -122.4194,
              ),
              latitudeDelta: 0.05,
              longitudeDelta: 0.05,
            ),
            height: 180,
            tileUrlTemplate: 'http://127.0.0.1:9000/tiles/{z}/{x}/{y}.png',
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(Image), findsNothing);
      expect(find.byType(ScriptingMapView), findsOneWidget);
    });

    testWidgets('ScriptingVideoPlayerView blocks SSRF video url and posterUrl',
        (tester) async {
      String? reportedError;
      await tester.pumpWidget(
        _wrapHost(
          ScriptingVideoPlayerView(
            title: 'Private Video',
            url: 'http://127.0.0.1:8080/internal.mp4',
            posterUrl: 'http://169.254.169.254/latest/meta-data/poster.jpg',
            onError: (msg) => reportedError = msg,
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(Image), findsNothing);
      expect(reportedError, isNotNull);
    });

    testWidgets('GbAvatarBadge blocks SSRF imageUrl and renders initials fallback',
        (tester) async {
      await tester.pumpWidget(
        _wrapHost(
          const GbAvatarBadge(
            label: 'Alice',
            imageUrl: 'http://10.0.0.1/avatar.png',
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(Image), findsNothing);
      expect(find.text('AL'), findsOneWidget);
    });
  });

  group('R26-A2 Fix 4: GbPickerControl FixedExtentScrollController lifecycle', () {
    const options = <GbPickerOption>[
      GbPickerOption(label: 'Alpha', value: 'a'),
      GbPickerOption(label: 'Beta', value: 'b'),
      GbPickerOption(label: 'Gamma', value: 'c'),
      GbPickerOption(label: 'Delta', value: 'd'),
    ];

    testWidgets(
        'inline wheel picker reuses FixedExtentScrollController across rebuilds and preserves position',
        (tester) async {
      var selected = 'b';
      var externalCounter = 0;
      late StateSetter hostSetState;

      await tester.pumpWidget(
        _wrapHost(
          StatefulBuilder(
            builder: (context, setState) {
              hostSetState = setState;
              return Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('Counter:$externalCounter'),
                  GbPickerControl(
                    title: 'Choice',
                    options: options,
                    selectedValue: selected,
                    style: 'wheel',
                    tier: GrassBagGlassTier.solid,
                    onChanged: (v) => setState(() => selected = v),
                  ),
                ],
              );
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      final pickerBefore =
          tester.widget<CupertinoPicker>(find.byType(CupertinoPicker));
      final ctrlBefore = pickerBefore.scrollController!;
      expect(ctrlBefore.selectedItem, 1);

      // Scroll wheel to index 3 ('d').
      ctrlBefore.jumpToItem(3);
      await tester.pumpAndSettle();
      expect(selected, 'd');
      expect(ctrlBefore.selectedItem, 3);

      // Trigger unrelated parent rebuild -> same controller instance & preserved position.
      hostSetState(() => externalCounter++);
      await tester.pump();

      final pickerAfter =
          tester.widget<CupertinoPicker>(find.byType(CupertinoPicker));
      expect(identical(pickerAfter.scrollController, ctrlBefore), isTrue);
      expect(ctrlBefore.selectedItem, 3);

      // Programmatic selectedValue update syncs cleanly without throwing.
      hostSetState(() => selected = 'a');
      await tester.pumpAndSettle();
      expect(ctrlBefore.selectedItem, 0);

      // Unmount disposes cleanly.
      await tester.pumpWidget(_wrapHost(const SizedBox.shrink()));
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'sheet wheel picker reuses FixedExtentScrollController and commits selected option',
        (tester) async {
      String? committed;

      await tester.pumpWidget(
        _wrapHost(
          GbGroupedCardScope(
            child: GbPickerControl(
              title: 'Wheel Sheet',
              options: options,
              selectedValue: 'a',
              style: 'wheel',
              tier: GrassBagGlassTier.solid,
              onChanged: (v) => committed = v,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Open the wheel sheet.
      await tester.tap(find.text('Wheel Sheet'));
      await tester.pumpAndSettle();

      final pickerBefore =
          tester.widget<CupertinoPicker>(find.byType(CupertinoPicker));
      final ctrl = pickerBefore.scrollController!;
      expect(ctrl.selectedItem, 0);

      // Scroll to index 2 ('c').
      ctrl.jumpToItem(2);
      await tester.pumpAndSettle();

      final pickerAfter =
          tester.widget<CupertinoPicker>(find.byType(CupertinoPicker));
      expect(identical(pickerAfter.scrollController, ctrl), isTrue);
      expect(ctrl.selectedItem, 2);

      // Confirm selection.
      await tester.tap(find.text('完成'));
      await tester.pumpAndSettle();

      expect(committed, 'c');
      expect(tester.takeException(), isNull);
    });
  });
}
