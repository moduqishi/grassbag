import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui_adapter/mini_app_theme.dart';
import 'package:grassbag/ui_adapter/scripting_runtime.dart';
import 'package:grassbag/ui_adapter/scripting_widget_renderer.dart';

ScriptingEngine _createEngine() => ScriptingEngine(
      files: const {'index.tsx': ''},
      entryFile: 'index.tsx',
      hostBindingsBuilder: (_) => const {},
    );

Widget _wrapHost(Widget child, {EdgeInsets padding = EdgeInsets.zero}) {
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);
  final theme = tokens.toMaterialTheme();
  final miniTheme = MiniAppThemeResolver.resolve(
    hostBrightness: Brightness.light,
    hostTokens: tokens,
    hostGlassTier: GrassBagGlassTier.solid,
  );
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: theme,
    home: MediaQuery(
      data: MediaQueryData(
        size: const Size(390, 844),
        padding: padding,
      ),
      child: MiniAppThemeScope(
        theme: miniTheme,
        child: Scaffold(
          backgroundColor: tokens.bgGrouped,
          body: child,
        ),
      ),
    ),
  );
}

void main() {
  group('Phase 2-A: View Lifecycle Modifiers', () {
    testWidgets('onAppear fires once after mount and onDisappear fires on unmount', (tester) async {
      final engine = _createEngine();
      var appearCount = 0;
      var disappearCount = 0;

      final node = ScriptingVNode(
        tag: 'Text',
        props: {
          'onAppear': ScriptingHostFunction.sync((_) {
            appearCount++;
            return null;
          }),
          'onDisappear': ScriptingHostFunction.sync((_) {
            disappearCount++;
            return null;
          }),
        },
        children: const ['Lifecycle Target'],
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

      expect(appearCount, 1);
      expect(disappearCount, 0);

      // Re-pumping same node should not re-fire onAppear.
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
      expect(appearCount, 1);

      // Unmount widget -> triggers onDisappear.
      await tester.pumpWidget(_wrapHost(const SizedBox.shrink()));
      await tester.pump();
      expect(disappearCount, 1);
    });

    testWidgets('task(id) launches on mount, cancels & restarts on id change, and cancels on dispose', (tester) async {
      final engine = _createEngine();
      final startedSignals = <Map<String, Object?>>[];
      final cancelledIndices = <int>[];

      ScriptingVNode buildNode(String taskId) => ScriptingVNode(
            tag: 'Text',
            props: {
              'task': {
                'id': taskId,
                'action': ScriptingHostFunction.async((args) async {
                  final idx = startedSignals.length;
                  final signal = args.first as Map<String, Object?>;
                  startedSignals.add(signal);
                  final addListener = signal['addEventListener'] as ScriptingCallable;
                  addListener.callSync([
                    'abort',
                    ScriptingHostFunction.sync((_) {
                      cancelledIndices.add(idx);
                      return null;
                    }),
                  ]);
                  return null;
                }),
              },
            },
            children: ['Task $taskId'],
          );

      await tester.pumpWidget(
        _wrapHost(
          ScriptingVNodeRenderer(
            node: buildNode('v1'),
            engine: engine,
            tier: GrassBagGlassTier.solid,
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(startedSignals.length, 1);
      expect(cancelledIndices, isEmpty);

      // Changing task id cancels task 0 and starts task 1.
      await tester.pumpWidget(
        _wrapHost(
          ScriptingVNodeRenderer(
            node: buildNode('v2'),
            engine: engine,
            tier: GrassBagGlassTier.solid,
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(cancelledIndices, [0]);
      expect(startedSignals.length, 2);

      // Unmounting cancels task 1.
      await tester.pumpWidget(_wrapHost(const SizedBox.shrink()));
      await tester.pump();
      expect(cancelledIndices, [0, 1]);
    });

    testWidgets('onChange supports initial:true and fires (oldValue, newValue) on updates', (tester) async {
      final engine = _createEngine();
      final records = <List<Object?>>[];

      ScriptingVNode buildNode(int count) => ScriptingVNode(
            tag: 'Text',
            props: {
              'onChange': {
                'of': count,
                'initial': true,
                'action': ScriptingHostFunction.sync((args) {
                  records.add(List<Object?>.from(args));
                  return null;
                }),
              },
            },
            children: ['Count $count'],
          );

      await tester.pumpWidget(
        _wrapHost(
          ScriptingVNodeRenderer(
            node: buildNode(10),
            engine: engine,
            tier: GrassBagGlassTier.solid,
          ),
        ),
      );
      await tester.pump();
      expect(records, [
        [10, 10],
      ]);

      // Same value should not re-trigger.
      await tester.pumpWidget(
        _wrapHost(
          ScriptingVNodeRenderer(
            node: buildNode(10),
            engine: engine,
            tier: GrassBagGlassTier.solid,
          ),
        ),
      );
      await tester.pump();
      expect(records.length, 1);

      // Updated value fires (10, 42).
      await tester.pumpWidget(
        _wrapHost(
          ScriptingVNodeRenderer(
            node: buildNode(42),
            engine: engine,
            tier: GrassBagGlassTier.solid,
          ),
        ),
      );
      await tester.pump();
      expect(records, [
        [10, 10],
        [10, 42],
      ]);
    });
  });

  group('Phase 2-A: Popover, SafeAreaInset, Layout, Scroll & Sheet Modifiers', () {
    testWidgets('popover presents in Overlay and dismisses when tapping outside', (tester) async {
      final engine = _createEngine();
      var dismissed = false;
      final presentedObs = ScriptingObservable(true, () {});

      final node = ScriptingVNode(
        tag: 'Button',
        props: {
          'title': 'Show Popover',
          'popover': {
            'isPresented': {'__gb_observable__': presentedObs},
            'arrowEdge': 'bottom',
            'onDismiss': ScriptingHostFunction.sync((_) {
              dismissed = true;
              return null;
            }),
            'content': ScriptingVNode(
              tag: 'Text',
              props: const {},
              children: const ['Popover Body Content'],
            ),
          },
        },
        children: const [],
      );

      await tester.pumpWidget(
        _wrapHost(
          Center(
            child: ScriptingVNodeRenderer(
              node: node,
              engine: engine,
              tier: GrassBagGlassTier.solid,
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(const ValueKey('scripting-popover-card')), findsOneWidget);
      expect(find.text('Popover Body Content'), findsOneWidget);

      await tester.tapAt(const Offset(5, 5));
      await tester.pump();

      expect(dismissed, isTrue);
      expect(presentedObs.value, isFalse);
    });

    testWidgets('safeAreaInset pins bottom bar and augments MediaQuery padding', (tester) async {
      final engine = _createEngine();
      final node = ScriptingVNode(
        tag: 'VStack',
        props: {
          'safeAreaInset': {
            'edge': 'bottom',
            'spacing': 8,
            'content': ScriptingVNode(
              tag: 'Text',
              props: const {'frame': {'height': 48}},
              children: const ['Pinned Bottom Bar'],
            ),
          },
        },
        children: [
          ScriptingVNode(tag: 'Text', props: const {}, children: const ['Main Body']),
        ],
      );

      await tester.pumpWidget(
        _wrapHost(
          SizedBox(
            width: 390,
            height: 600,
            child: ScriptingVNodeRenderer(
              node: node,
              engine: engine,
              tier: GrassBagGlassTier.solid,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(find.text('Main Body'), findsOneWidget);
      expect(find.text('Pinned Bottom Bar'), findsOneWidget);
      final barRect = tester.getRect(find.text('Pinned Bottom Bar'));
      expect(barRect.bottom, greaterThan(500));
    });

    testWidgets('ZStack orders children by zIndex', (tester) async {
      final engine = _createEngine();
      final node = ScriptingVNode(
        tag: 'ZStack',
        props: const {},
        children: [
          ScriptingVNode(
            tag: 'Text',
            props: const {'zIndex': 10},
            children: const ['Top Layer'],
          ),
          ScriptingVNode(
            tag: 'Text',
            props: const {'zIndex': 1},
            children: const ['Bottom Layer'],
          ),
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
      await tester.pump();

      // In Flutter Stack, later children paint on top.
      final stack = tester.widget<Stack>(
        find.ancestor(of: find.text('Top Layer'), matching: find.byType(Stack)).first,
      );
      expect(stack.children.length, 2);
      final topIdx = stack.children.indexWhere(
        (w) => find.descendant(of: find.byWidget(w), matching: find.text('Top Layer')).evaluate().isNotEmpty,
      );
      final bottomIdx = stack.children.indexWhere(
        (w) => find.descendant(of: find.byWidget(w), matching: find.text('Bottom Layer')).evaluate().isNotEmpty,
      );
      expect(topIdx, greaterThan(bottomIdx));
    });

    testWidgets('allowsHitTesting:false blocks pointer taps', (tester) async {
      final engine = _createEngine();
      var tapped = false;
      final node = ScriptingVNode(
        tag: 'VStack',
        props: {
          'allowsHitTesting': false,
          'onTapGesture': ScriptingHostFunction.sync((_) {
            tapped = true;
            return null;
          }),
        },
        children: [
          ScriptingVNode(tag: 'Text', props: const {}, children: const ['Blocked Tap']),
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
      await tester.pump();

      await tester.tap(find.text('Blocked Tap'), warnIfMissed: false);
      await tester.pump();
      expect(tapped, isFalse);
    });

    testWidgets('scrollDisabled:true applies NeverScrollableScrollPhysics', (tester) async {
      final engine = _createEngine();
      final node = ScriptingVNode(
        tag: 'ScrollView',
        props: const {
          'scrollDisabled': true,
          'scrollIndicators': 'hidden',
        },
        children: [
          for (var i = 0; i < 25; i++)
            ScriptingVNode(
              tag: 'Text',
              props: const {'padding': 12},
              children: ['Row $i'],
            ),
        ],
      );

      await tester.pumpWidget(
        _wrapHost(
          SizedBox(
            height: 300,
            child: ScriptingVNodeRenderer(
              node: node,
              engine: engine,
              tier: GrassBagGlassTier.solid,
            ),
          ),
        ),
      );
      await tester.pump();

      final scrollView = tester.widget<CustomScrollView>(find.byType(CustomScrollView));
      expect(scrollView.physics, isA<NeverScrollableScrollPhysics>());
    });

    testWidgets('sheet honors presentationDragIndicator:hidden and interactiveDismissDisabled:true', (tester) async {
      final engine = _createEngine();
      var dismissed = false;
      final node = ScriptingVNode(
        tag: 'VStack',
        props: {
          'sheet': {
            'isPresented': true,
            'title': 'Locked Sheet',
            'presentationDragIndicator': 'hidden',
            'interactiveDismissDisabled': true,
            'onDismiss': ScriptingHostFunction.sync((_) {
              dismissed = true;
              return null;
            }),
            'content': ScriptingVNode(
              tag: 'Text',
              props: const {},
              children: const ['Sheet Inner'],
            ),
          },
        },
        children: [
          ScriptingVNode(tag: 'Text', props: const {}, children: const ['Host']),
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
      await tester.pump();

      expect(find.text('Sheet Inner'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('scripting-interactive-sheet-drag-indicator')),
        findsNothing,
      );

      // Tapping backdrop must NOT dismiss when interactiveDismissDisabled is true.
      await tester.tapAt(const Offset(10, 10));
      await tester.pump();
      expect(dismissed, isFalse);
    });

    testWidgets('visual filters & typography modifiers render without error', (tester) async {
      final engine = _createEngine();
      final node = ScriptingVNode(
        tag: 'VStack',
        props: const {'spacing': 8},
        children: [
          ScriptingVNode(
            tag: 'Text',
            props: const {
              'bold': true,
              'italic': true,
              'underline': true,
              'strikethrough': true,
              'kerning': 1.5,
              'lineSpacing': 6,
              'monospacedDigit': true,
              'minimumScaleFactor': 0.5,
              'textSelection': 'enabled',
            },
            children: const ['Styled Selectable 12345'],
          ),
          ScriptingVNode(
            tag: 'Text',
            props: const {
              'redacted': 'placeholder',
              'brightness': 0.1,
              'contrast': 1.2,
              'saturation': 0.8,
              'grayscale': 0.5,
              'blendMode': 'multiply',
              'rotation3DEffect': {
                'degrees': 15,
                'axis': {'x': 0, 'y': 1, 'z': 0},
              },
            },
            children: const ['Filtered & Redacted'],
          ),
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
      await tester.pump();

      expect(find.byType(SelectableText), findsOneWidget);
      expect(find.byType(FittedBox), findsOneWidget);
      expect(find.byType(ColorFiltered), findsOneWidget);
    });
  });

  group('Phase 2-A: Implicit Animation & Transition Engine', () {
    testWidgets('implicit animation smoothly interpolates opacity when value changes', (tester) async {
      final engine = _createEngine();

      ScriptingVNode buildNode(bool faded) => ScriptingVNode(
            tag: 'Text',
            props: {
              'opacity': faded ? 0.2 : 1.0,
              'animation': {
                'animation': {'kind': 'linear', 'duration': 0.4},
                'value': faded,
              },
            },
            children: const ['Animated Label'],
          );

      await tester.pumpWidget(
        _wrapHost(
          ScriptingVNodeRenderer(
            node: buildNode(false),
            engine: engine,
            tier: GrassBagGlassTier.solid,
          ),
        ),
      );
      await tester.pump();

      // Trigger animated transition from opacity 1.0 -> 0.2 over 400ms.
      await tester.pumpWidget(
        _wrapHost(
          ScriptingVNodeRenderer(
            node: buildNode(true),
            engine: engine,
            tier: GrassBagGlassTier.solid,
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));

      final midOpacity = tester.widget<Opacity>(
        find.ancestor(of: find.text('Animated Label'), matching: find.byType(Opacity)).first,
      );
      expect(midOpacity.opacity, greaterThan(0.3));
      expect(midOpacity.opacity, lessThan(0.9));

      await tester.pumpAndSettle();
      final endOpacity = tester.widget<Opacity>(
        find.ancestor(of: find.text('Animated Label'), matching: find.byType(Opacity)).first,
      );
      expect(endOpacity.opacity, closeTo(0.2, 0.01));
    });
  });

  group('Phase 2-A: Advanced Gestures Engine', () {
    testWidgets('DragGesture reports translation, location, startLocation & velocity', (tester) async {
      final engine = _createEngine();
      final changedEvents = <Map<String, Object?>>[];
      Map<String, Object?>? endedEvent;

      final node = ScriptingVNode(
        tag: 'VStack',
        props: {
          'frame': {'width': 200, 'height': 200},
          'background': '#3366FF',
          'gesture': {
            'kind': 'drag',
            'onChanged': ScriptingHostFunction.sync((args) {
              changedEvents.add(Map<String, Object?>.from(args.first as Map));
              return null;
            }),
            'onEnded': ScriptingHostFunction.sync((args) {
              endedEvent = Map<String, Object?>.from(args.first as Map);
              return null;
            }),
          },
        },
        children: [
          ScriptingVNode(tag: 'Text', props: const {}, children: const ['Drag Me']),
        ],
      );

      await tester.pumpWidget(
        _wrapHost(
          Center(
            child: ScriptingVNodeRenderer(
              node: node,
              engine: engine,
              tier: GrassBagGlassTier.solid,
            ),
          ),
        ),
      );
      await tester.pump();

      await tester.drag(find.text('Drag Me'), const Offset(60, 40));
      await tester.pump();

      expect(changedEvents, isNotEmpty);
      expect(endedEvent, isNotNull);
      final translation = endedEvent!['translation'] as Map;
      expect((translation['width'] as num).toDouble(), greaterThan(30));
      expect((translation['height'] as num).toDouble(), greaterThan(15));
      expect(endedEvent!['startLocation'], isA<Map>());
      expect(endedEvent!['location'], isA<Map>());
      expect(endedEvent!['velocity'], isA<Map>());
    });

    testWidgets('SpatialTapGesture reports tap location', (tester) async {
      final engine = _createEngine();
      Map<String, Object?>? tapPayload;

      final node = ScriptingVNode(
        tag: 'VStack',
        props: {
          'frame': {'width': 200, 'height': 120},
          'gesture': {
            'kind': 'spatialTap',
            'onEnded': ScriptingHostFunction.sync((args) {
              tapPayload = Map<String, Object?>.from(args.first as Map);
              return null;
            }),
          },
        },
        children: [
          ScriptingVNode(tag: 'Text', props: const {}, children: const ['Spatial Target']),
        ],
      );

      await tester.pumpWidget(
        _wrapHost(
          Center(
            child: ScriptingVNodeRenderer(
              node: node,
              engine: engine,
              tier: GrassBagGlassTier.solid,
            ),
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.text('Spatial Target'));
      await tester.pump();

      expect(tapPayload, isNotNull);
      final loc = tapPayload!['location'] as Map;
      expect(loc['x'], isA<num>());
      expect(loc['y'], isA<num>());
    });
  });

  group('Phase 2-A: TimelineView, ViewThatFits & NavigationDestination', () {
    testWidgets('TimelineView periodic ticks with Date context and disposes cleanly', (tester) async {
      final engine = _createEngine();
      var tickCount = 0;
      String? lastIsoDate;

      final node = ScriptingVNode(
        tag: 'TimelineView',
        props: {
          'schedule': {'kind': 'periodic', 'by': 0.1},
          'content': ScriptingHostFunction.sync((args) {
            tickCount++;
            final ctx = args.first as Map;
            lastIsoDate = ctx['date']?.toString();
            return ScriptingVNode(
              tag: 'Text',
              props: const {},
              children: ['Tick $tickCount'],
            );
          }),
        },
        children: const [],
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
      expect(find.text('Tick 1'), findsOneWidget);
      expect(lastIsoDate, isNotNull);

      await tester.pump(const Duration(milliseconds: 110));
      await tester.pump(const Duration(milliseconds: 110));
      expect(tickCount, greaterThanOrEqualTo(3));

      // Dispose and ensure no pending timers remain.
      await tester.pumpWidget(_wrapHost(const SizedBox.shrink()));
      await tester.pump(const Duration(milliseconds: 300));
      final countAfterDispose = tickCount;
      await tester.pump(const Duration(milliseconds: 300));
      expect(tickCount, countAfterDispose);
    });

    testWidgets('ViewThatFits picks the first child that fits available width', (tester) async {
      final engine = _createEngine();
      final node = ScriptingVNode(
        tag: 'ViewThatFits',
        props: const {'in': 'horizontal'},
        children: [
          ScriptingVNode(
            tag: 'Text',
            props: const {'frame': {'width': 320, 'height': 32}},
            children: const ['Wide Layout'],
          ),
          ScriptingVNode(
            tag: 'Text',
            props: const {'frame': {'width': 120, 'height': 32}},
            children: const ['Compact Layout'],
          ),
        ],
      );

      // Narrow parent (200pt): Wide Layout (320pt) overflows -> picks Compact Layout (120pt).
      await tester.pumpWidget(
        _wrapHost(
          Center(
            child: SizedBox(
              width: 200,
              height: 80,
              child: ScriptingVNodeRenderer(
                node: node,
                engine: engine,
                tier: GrassBagGlassTier.solid,
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final compactSize = tester.getSize(find.byType(ScriptingVNodeRenderer));
      expect(compactSize.width, lessThanOrEqualTo(200));
      expect(tester.getSize(find.text('Compact Layout')).width, lessThanOrEqualTo(120));

      // Wide parent (360pt): Wide Layout (320pt) fits -> picks Wide Layout.
      await tester.pumpWidget(
        _wrapHost(
          Center(
            child: SizedBox(
              width: 360,
              height: 80,
              child: ScriptingVNodeRenderer(
                node: node,
                engine: engine,
                tier: GrassBagGlassTier.solid,
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(tester.getSize(find.text('Wide Layout')).width, greaterThanOrEqualTo(100));
    });

    testWidgets('NavigationDestination resolves declarative path and NavigationLink(value:) routes', (tester) async {
      final engine = _createEngine();
      final pathObs = ScriptingObservable(<Object?>[], () {});

      ScriptingVNode buildNavTree() => ScriptingVNode(
            tag: 'NavigationStack',
            props: {
              'navigationTitle': 'Home',
              'path': {'__gb_observable__': pathObs},
            },
            children: [
              ScriptingVNode(
                tag: 'VStack',
                props: const {'spacing': 8},
                children: [
                  ScriptingVNode(
                    tag: 'NavigationLink',
                    props: const {'title': 'Open Detail', 'value': 'item-42'},
                    children: const [],
                  ),
                ],
              ),
              ScriptingVNode(
                tag: 'NavigationDestination',
                props: {
                  'for': 'string',
                  'destination': ScriptingHostFunction.sync((args) {
                    final routeVal = args.first?.toString() ?? '';
                    return ScriptingVNode(
                      tag: 'Text',
                      props: {'navigationTitle': 'Detail $routeVal'},
                      children: ['Resolved Destination: $routeVal'],
                    );
                  }),
                },
                children: const [],
              ),
            ],
          );

      await tester.pumpWidget(
        _wrapHost(
          ScriptingVNodeRenderer(
            node: buildNavTree(),
            engine: engine,
            tier: GrassBagGlassTier.solid,
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Open Detail'), findsOneWidget);
      expect(find.text('Resolved Destination: item-42'), findsNothing);

      // Tap NavigationLink(value: 'item-42') -> appends to pathObs.
      await tester.tap(find.text('Open Detail'));
      await tester.pump();

      expect(pathObs.value, ['item-42']);

      // Re-render with updated path -> pushes NavigationDestination onto stack!
      await tester.pumpWidget(
        _wrapHost(
          ScriptingVNodeRenderer(
            node: buildNavTree(),
            engine: engine,
            tier: GrassBagGlassTier.solid,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Resolved Destination: item-42'), findsOneWidget);
    });
  });
}
