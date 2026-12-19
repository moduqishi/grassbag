import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/grassbag_ios27_primitives.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui_adapter/mini_app_theme.dart';
import 'package:grassbag/ui_adapter/scripting_navigation_shell.dart';
import 'package:grassbag/ui_adapter/scripting_runtime.dart';
import 'package:grassbag/ui_adapter/scripting_widget_renderer.dart';

bool _p1cFontsLoaded = false;

Future<void> _loadMacFonts() async {
  if (_p1cFontsLoaded) return;
  _p1cFontsLoaded = true;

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
  await tryLoad('SF Pro Rounded', [
    '/System/Library/Fonts/SFNSRounded.ttf',
    '/System/Library/Fonts/SFNS.ttf',
  ]);
  await tryLoad('SF Mono', ['/System/Library/Fonts/SFNSMono.ttf']);
  await tryLoad('Georgia', [
    '/System/Library/Fonts/Supplemental/Georgia.ttf',
    '/System/Library/Fonts/Supplemental/Georgia Bold.ttf',
  ]);
  await tryLoad('HiraginoSansGB', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
  ]);
  await tryLoad('Roboto', [
    '/System/Library/Fonts/SFNS.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);
  await tryLoad('FlutterTest', [
    '/System/Library/Fonts/SFNS.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);

  final home = Platform.environment['HOME'] ?? '';
  final direct =
      '$home/.pub-cache/hosted/pub.dev/cupertino_icons-1.0.9/assets/CupertinoIcons.ttf';
  if (File(direct).existsSync()) {
    await tryLoad('packages/cupertino_icons/CupertinoIcons', [direct]);
  }
}

ScriptingEngine _createEngine() => ScriptingEngine(
      files: const {'index.tsx': ''},
      entryFile: 'index.tsx',
      hostBindingsBuilder: (_) => const {},
    );

Widget _wrapHost({
  required Brightness brightness,
  required Widget child,
}) {
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  final theme = tokens.toMaterialTheme();
  final miniTheme = MiniAppThemeResolver.resolve(
    hostBrightness: brightness,
    hostTokens: tokens,
    hostGlassTier: GrassBagGlassTier.solid,
  );
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: theme.copyWith(
      textTheme: theme.textTheme.apply(
        fontFamily: 'SFPro',
        fontFamilyFallback: const ['HiraginoSansGB'],
      ),
    ),
    home: MiniAppThemeScope(
      theme: miniTheme,
      child: Scaffold(
        backgroundColor: tokens.bgGrouped,
        body: child,
      ),
    ),
  );
}

ScriptingVNode _buildShowcaseVNode() {
  return ScriptingVNode(
    tag: 'VStack',
    props: const {'spacing': 12},
    children: [
      ScriptingVNode(
        tag: 'VStack',
        props: const {'spacing': 4},
        children: [
          ScriptingVNode(tag: 'Text', props: const {'font': 'largeTitle'}, children: const ['Large Title 34pt']),
          ScriptingVNode(tag: 'Text', props: const {'font': 'title'}, children: const ['Title 28pt']),
          ScriptingVNode(tag: 'Text', props: const {'font': 'headline'}, children: const ['Headline 17pt SemiBold']),
          ScriptingVNode(tag: 'Text', props: const {'font': 'body'}, children: const ['Body 17pt Regular']),
          ScriptingVNode(tag: 'Text', props: const {'font': 'subheadline'}, children: const ['Subheadline 15pt']),
          ScriptingVNode(tag: 'Text', props: const {'font': 'footnote'}, children: const ['Footnote 13pt']),
          ScriptingVNode(tag: 'Text', props: const {'font': 'caption'}, children: const ['Caption 12pt']),
          ScriptingVNode(
            tag: 'Text',
            props: const {
              'font': {'size': 15, 'weight': 'medium', 'design': 'monospaced'},
            },
            children: const ['Monospaced 15pt Medium'],
          ),
        ],
      ),
      ScriptingVNode(
        tag: 'HStack',
        props: const {'spacing': 10},
        children: [
          ScriptingVNode(tag: 'Button', props: const {'title': 'Default'}, children: const []),
          ScriptingVNode(
            tag: 'Button',
            props: const {'title': 'Bordered', 'buttonStyle': 'bordered'},
            children: const [],
          ),
          ScriptingVNode(
            tag: 'Button',
            props: const {'title': 'Prominent', 'buttonStyle': 'borderedProminent'},
            children: const [],
          ),
          ScriptingVNode(
            tag: 'Button',
            props: const {'title': 'Delete', 'role': 'destructive'},
            children: const [],
          ),
        ],
      ),
      ScriptingVNode(
        tag: 'Button',
        props: const {'buttonStyle': 'borderedProminent'},
        children: [
          ScriptingVNode(
            tag: 'HStack',
            props: const {'spacing': 6},
            children: [
              ScriptingVNode(tag: 'Image', props: const {'systemName': 'sparkles'}, children: const []),
              ScriptingVNode(tag: 'Text', props: const {}, children: const ['Custom HStack Prominent']),
            ],
          ),
        ],
      ),
      ScriptingVNode(
        tag: 'HStack',
        props: const {'spacing': 10, 'alignment': 'top'},
        children: [
          ScriptingVNode(
            tag: 'VStack',
            props: const {'flex': 1, 'frame': {'maxWidth': double.infinity}},
            children: [
              ScriptingVNode(
                tag: 'List',
                props: const {'listStyle': 'insetGrouped'},
                children: [
                  ScriptingVNode(
                    tag: 'Section',
                    props: const {'header': 'General Settings', 'footer': 'InsetGrouped 44pt rows'},
                    children: [
                      ScriptingVNode(
                        tag: 'Label',
                        props: const {'title': 'Wi-Fi', 'systemImage': 'wifi'},
                        children: const [],
                      ),
                      ScriptingVNode(
                        tag: 'Button',
                        props: const {'title': 'Reset Network', 'role': 'destructive'},
                        children: const [],
                      ),
                    ],
                  ),
                ],
              ),
            ],
          ),
          ScriptingVNode(
            tag: 'VStack',
            props: const {'flex': 1, 'frame': {'maxWidth': double.infinity}},
            children: [
              ScriptingVNode(
                tag: 'List',
                props: const {'listStyle': 'plain'},
                children: [
                  ScriptingVNode(
                    tag: 'Section',
                    props: const {'header': 'Plain List', 'footer': 'No card frame'},
                    children: [
                      ScriptingVNode(tag: 'Text', props: const {}, children: const ['Plain Row A']),
                      ScriptingVNode(tag: 'Text', props: const {}, children: const ['Plain Row B']),
                    ],
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
    ],
  );
}

ScriptingVNode _buildOverlayShowcaseVNode() {
  return ScriptingVNode(
    tag: 'VStack',
    props: const {'spacing': 8, 'padding': 12},
    children: [
      ScriptingVNode(tag: 'Text', props: const {'font': 'headline'}, children: const ['Overlay Modal Host']),
      ScriptingVNode(
        tag: 'VStack',
        props: {
          'cornerRadius': 12,
          'alert': {
            'isPresented': true,
            'title': 'SwiftUI Alert',
            'message': 'Rendered via Overlay, never clipped by parent.',
            'actions': [
              ScriptingVNode(tag: 'Button', props: const {'title': 'Cancel', 'role': 'cancel'}, children: const []),
              ScriptingVNode(tag: 'Button', props: const {'title': 'Confirm'}, children: const []),
            ],
          },
        },
        children: [
          ScriptingVNode(tag: 'Text', props: const {}, children: const ['Clipped Card Content']),
        ],
      ),
    ],
  );
}

Future<void> _capturePanel(
  WidgetTester tester,
  GlobalKey key,
  String outPath,
) async {
  await tester.runAsync(() async {
    final boundary =
        key.currentContext?.findRenderObject() as RenderRepaintBoundary?;
    if (boundary == null) return;
    final img = await boundary.toImage(pixelRatio: 2.0);
    final data = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    if (data == null) return;
    final file = File(outPath);
    file.parent.createSync(recursive: true);
    await file.writeAsBytes(data.buffer.asUint8List());
  });
}

void main() {
  group('Phase 1-C: SwiftUI HIG 1:1 Visual & Layout Parity', () {
    testWidgets('1. Dynamic Type all 11 levels + Font.system(size, weight, design)', (tester) async {
      final engine = _createEngine();
      const expected = <String, ({double size, FontWeight weight, double lineHeight})>{
        'largeTitle': (size: 34.0, weight: FontWeight.w400, lineHeight: 41.0),
        'title': (size: 28.0, weight: FontWeight.w400, lineHeight: 34.0),
        'title2': (size: 22.0, weight: FontWeight.w400, lineHeight: 28.0),
        'title3': (size: 20.0, weight: FontWeight.w400, lineHeight: 25.0),
        'headline': (size: 17.0, weight: FontWeight.w600, lineHeight: 22.0),
        'body': (size: 17.0, weight: FontWeight.w400, lineHeight: 22.0),
        'callout': (size: 16.0, weight: FontWeight.w400, lineHeight: 21.0),
        'subheadline': (size: 15.0, weight: FontWeight.w400, lineHeight: 20.0),
        'footnote': (size: 13.0, weight: FontWeight.w400, lineHeight: 18.0),
        'caption': (size: 12.0, weight: FontWeight.w400, lineHeight: 16.0),
        'caption2': (size: 11.0, weight: FontWeight.w400, lineHeight: 13.0),
      };

      final node = ScriptingVNode(
        tag: 'VStack',
        props: const {},
        children: [
          for (final key in expected.keys)
            ScriptingVNode(tag: 'Text', props: {'font': key}, children: ['DT_$key']),
          ScriptingVNode(tag: 'Text', props: const {}, children: const ['DT_default']),
          ScriptingVNode(
            tag: 'Text',
            props: const {
              'font': {'size': 19, 'weight': 'semibold', 'design': 'rounded'},
            },
            children: const ['DT_rounded'],
          ),
          ScriptingVNode(
            tag: 'Text',
            props: const {
              'font': {'size': 14, 'weight': 'medium', 'design': 'monospaced'},
            },
            children: const ['DT_mono'],
          ),
          ScriptingVNode(
            tag: 'Text',
            props: const {
              'font': {'size': 18, 'weight': 'bold', 'design': 'serif'},
            },
            children: const ['DT_serif'],
          ),
        ],
      );

      await tester.pumpWidget(
        _wrapHost(
          brightness: Brightness.light,
          child: SingleChildScrollView(
            child: ScriptingVNodeRenderer(
              node: node,
              engine: engine,
              tier: GrassBagGlassTier.solid,
            ),
          ),
        ),
      );

      for (final entry in expected.entries) {
        final w = tester.widget<Text>(find.text('DT_${entry.key}'));
        expect(w.style?.fontSize, entry.value.size, reason: '${entry.key} fontSize');
        expect(w.style?.fontWeight, entry.value.weight, reason: '${entry.key} fontWeight');
        expect(
          w.style?.height,
          closeTo(entry.value.lineHeight / entry.value.size, 0.01),
          reason: '${entry.key} lineHeight',
        );
      }

      final defaultText = tester.widget<Text>(find.text('DT_default'));
      expect(defaultText.style?.fontSize, 17.0);
      expect(defaultText.style?.fontWeight, FontWeight.w400);

      final roundedText = tester.widget<Text>(find.text('DT_rounded'));
      expect(roundedText.style?.fontSize, 19.0);
      expect(roundedText.style?.fontWeight, FontWeight.w600);
      expect(roundedText.style?.fontFamily, 'SF Pro Rounded');

      final monoText = tester.widget<Text>(find.text('DT_mono'));
      expect(monoText.style?.fontSize, 14.0);
      expect(monoText.style?.fontWeight, FontWeight.w500);
      expect(monoText.style?.fontFamily, 'SF Mono');

      final serifText = tester.widget<Text>(find.text('DT_serif'));
      expect(serifText.style?.fontSize, 18.0);
      expect(serifText.style?.fontWeight, FontWeight.w700);
      expect(serifText.style?.fontFamily, 'New York');
    });

    testWidgets('2. VStack defaults to center alignment & 8pt spacing without stretching non-leaf children', (tester) async {
      final engine = _createEngine();
      final node = ScriptingVNode(
        tag: 'VStack',
        props: const {},
        children: [
          ScriptingVNode(
            tag: 'HStack',
            props: const {},
            children: [
              ScriptingVNode(tag: 'Text', props: const {}, children: const ['Compact']),
            ],
          ),
          ScriptingVNode(
            tag: 'Button',
            props: const {'title': 'CenteredBtn', 'buttonStyle': 'bordered'},
            children: const [],
          ),
        ],
      );

      await tester.pumpWidget(
        _wrapHost(
          brightness: Brightness.light,
          child: SizedBox(
            width: 400,
            child: Align(
              alignment: Alignment.topCenter,
              child: ScriptingVNodeRenderer(
                node: node,
                engine: engine,
                tier: GrassBagGlassTier.solid,
              ),
            ),
          ),
        ),
      );

      final col = tester.widget<Column>(find.byType(Column).first);
      expect(col.crossAxisAlignment, CrossAxisAlignment.center);
      // Verify default 8pt spacing SizedBox between the two children
      final spacerBox = col.children.whereType<SizedBox>().firstWhere((b) => b.height != null);
      expect(spacerBox.height, 8.0);
      // Non-leaf HStack / Button must NOT stretch to full 400px width
      final btnWidth = tester.getSize(find.text('CenteredBtn')).width;
      expect(btnWidth, lessThan(200.0));
    });

    testWidgets('2b. Spacer inside unbounded VStack & HStack never crashes', (tester) async {
      final engine = _createEngine();
      final node = ScriptingVNode(
        tag: 'VStack',
        props: const {},
        children: [
          ScriptingVNode(tag: 'Text', props: const {}, children: const ['Top']),
          ScriptingVNode(tag: 'Spacer', props: const {'minLength': 16}, children: const []),
          ScriptingVNode(
            tag: 'HStack',
            props: const {},
            children: [
              ScriptingVNode(tag: 'Text', props: const {}, children: const ['Left']),
              ScriptingVNode(tag: 'Spacer', props: const {}, children: const []),
              ScriptingVNode(tag: 'Text', props: const {}, children: const ['Right']),
            ],
          ),
        ],
      );

      await tester.pumpWidget(
        _wrapHost(
          brightness: Brightness.light,
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: SingleChildScrollView(
              child: ScriptingVNodeRenderer(
                node: node,
                engine: engine,
                tier: GrassBagGlassTier.solid,
              ),
            ),
          ),
        ),
      );

      expect(tester.takeException(), isNull);
      expect(find.text('Top'), findsOneWidget);
      expect(find.text('Left'), findsOneWidget);
      expect(find.text('Right'), findsOneWidget);
    });

    testWidgets('3. List(insetGrouped) 44pt row height, UPPERCASE 13pt header, and List(plain) zero card frame', (tester) async {
      final engine = _createEngine();

      // 3a. insetGrouped
      final groupedNode = ScriptingVNode(
        tag: 'List',
        props: const {'listStyle': 'insetGrouped'},
        children: [
          ScriptingVNode(
            tag: 'Section',
            props: const {'header': 'General', 'footer': 'Helper footer text'},
            children: [
              ScriptingVNode(tag: 'Text', props: const {}, children: const ['Row One']),
              ScriptingVNode(
                tag: 'Label',
                props: const {'title': 'Wi-Fi', 'systemImage': 'wifi'},
                children: const [],
              ),
            ],
          ),
        ],
      );

      await tester.pumpWidget(
        _wrapHost(
          brightness: Brightness.light,
          child: ScriptingVNodeRenderer(
            node: groupedNode,
            engine: engine,
            tier: GrassBagGlassTier.solid,
          ),
        ),
      );

      // Header is 13pt Regular UPPERCASE
      final headerWidget = tester.widget<Text>(find.text('GENERAL'));
      expect(headerWidget.style?.fontSize, 13.0);
      expect(headerWidget.style?.fontWeight, FontWeight.w400);

      // Footer is 13pt Regular
      final footerWidget = tester.widget<Text>(find.text('Helper footer text'));
      expect(footerWidget.style?.fontSize, 13.0);

      // Rows have >= 44pt minHeight
      final rowBox = tester.widget<ConstrainedBox>(
        find
            .ancestor(of: find.text('Row One'), matching: find.byType(ConstrainedBox))
            .first,
      );
      expect(rowBox.constraints.minHeight, greaterThanOrEqualTo(44.0));

      // Divider before icon-leading Label row is indented >= 44pt
      final divider = tester.widget<Divider>(find.byType(Divider).first);
      expect(divider.indent, greaterThanOrEqualTo(44.0));

      // 3b. plain listStyle: Section must NOT draw a card frame
      final plainNode = ScriptingVNode(
        tag: 'List',
        props: const {'listStyle': 'plain'},
        children: [
          ScriptingVNode(
            tag: 'Section',
            props: const {'header': 'Plain Section'},
            children: [
              ScriptingVNode(tag: 'Text', props: const {}, children: const ['Plain Alpha']),
              ScriptingVNode(tag: 'Text', props: const {}, children: const ['Plain Beta']),
            ],
          ),
        ],
      );

      await tester.pumpWidget(
        _wrapHost(
          brightness: Brightness.light,
          child: ScriptingVNodeRenderer(
            node: plainNode,
            engine: engine,
            tier: GrassBagGlassTier.solid,
          ),
        ),
      );

      expect(find.byType(GrassBagNeutralGlassCard), findsNothing);
      final plainScope = tester.widget<ScriptingListStyleScope>(
        find.byType(ScriptingListStyleScope).first,
      );
      expect(plainScope.style, ScriptingListStyle.plain);
      expect(find.text('Plain Alpha'), findsOneWidget);
      expect(find.text('Plain Beta'), findsOneWidget);
    });

    testWidgets('3c. Long List uses SliverList.builder lazy virtualization', (tester) async {
      final engine = _createEngine();
      final longList = ScriptingVNode(
        tag: 'List',
        props: const {'listStyle': 'plain'},
        children: [
          for (var i = 0; i < 200; i++)
            ScriptingVNode(tag: 'Text', props: const {}, children: ['LazyRow_$i']),
        ],
      );

      await tester.pumpWidget(
        _wrapHost(
          brightness: Brightness.light,
          child: ScriptingVNodeRenderer(
            node: longList,
            engine: engine,
            tier: GrassBagGlassTier.solid,
          ),
        ),
      );

      expect(find.byType(SliverList), findsOneWidget);
      expect(find.text('LazyRow_0'), findsOneWidget);
      // Row 199 must NOT be built eagerly when viewport is at top!
      expect(find.text('LazyRow_199'), findsNothing);
    });

    testWidgets('4. Button default borderless style & custom VNode child borderedProminent wrapper', (tester) async {
      final engine = _createEngine();
      final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);

      final node = ScriptingVNode(
        tag: 'VStack',
        props: const {'spacing': 12},
        children: [
          ScriptingVNode(tag: 'Button', props: const {'title': 'AutoBtn'}, children: const []),
          ScriptingVNode(
            tag: 'Button',
            props: const {'title': 'DestructiveBtn', 'role': 'destructive'},
            children: const [],
          ),
          ScriptingVNode(
            tag: 'Button',
            props: const {'buttonStyle': 'borderedProminent'},
            children: [
              ScriptingVNode(
                tag: 'HStack',
                props: const {'spacing': 6},
                children: [
                  ScriptingVNode(tag: 'Image', props: const {'systemName': 'sparkles'}, children: const []),
                  ScriptingVNode(tag: 'Text', props: const {}, children: const ['CustomProminent']),
                ],
              ),
            ],
          ),
        ],
      );

      await tester.pumpWidget(
        _wrapHost(
          brightness: Brightness.light,
          child: ScriptingVNodeRenderer(
            node: node,
            engine: engine,
            tier: GrassBagGlassTier.solid,
          ),
        ),
      );

      // Default automatic button outside List: 17pt accentColor, NO solid pill container
      final autoText = tester.widget<Text>(find.text('AutoBtn'));
      expect(autoText.style?.fontSize, 17.0);
      expect(autoText.style?.color, tokens.primary);
      final autoDecoratedAncestors = find
          .ancestor(of: find.text('AutoBtn'), matching: find.byType(Container))
          .evaluate()
          .where((e) => (e.widget as Container).decoration is ShapeDecoration);
      expect(autoDecoratedAncestors, isEmpty);

      // Destructive button uses system red (tokens.err)
      final destText = tester.widget<Text>(find.text('DestructiveBtn'));
      expect(destText.style?.color, tokens.err);

      // Custom VNode child with buttonStyle="borderedProminent" MUST have solid accentColor ShapeDecoration!
      final prominentContainers = find
          .ancestor(of: find.text('CustomProminent'), matching: find.byType(Container))
          .evaluate()
          .map((e) => (e.widget as Container).decoration)
          .whereType<ShapeDecoration>()
          .where((d) => d.color == tokens.primary);
      expect(prominentContainers, isNotEmpty);
    });

    testWidgets('5. Overlay-level alert & sheet render via OverlayPortal even inside unbounded / ClipRRect parent', (tester) async {
      final engine = _createEngine();

      // 5a. Alert inside unbounded SingleChildScrollView + ClipRRect
      final alertNode = ScriptingVNode(
        tag: 'VStack',
        props: {
          'alert': {
            'isPresented': true,
            'title': 'Overlay Alert Title',
            'message': 'Should appear in OverlayPortal',
            'actions': [
              ScriptingVNode(tag: 'Button', props: const {'title': 'OK'}, children: const []),
            ],
          },
        },
        children: [
          ScriptingVNode(tag: 'Text', props: const {}, children: const ['HostBody']),
        ],
      );

      await tester.pumpWidget(
        _wrapHost(
          brightness: Brightness.light,
          child: SingleChildScrollView(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: ScriptingVNodeRenderer(
                node: alertNode,
                engine: engine,
                tier: GrassBagGlassTier.solid,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byType(OverlayPortal), findsOneWidget);
      expect(find.byKey(const ValueKey('scripting-overlay-alert-backdrop')), findsOneWidget);
      expect(find.text('Overlay Alert Title'), findsOneWidget);

      // 5b. Sheet inside unbounded SingleChildScrollView renders via OverlayPortal with bounded: true
      final sheetNode = ScriptingVNode(
        tag: 'VStack',
        props: {
          'sheet': {
            'isPresented': true,
            'title': 'Overlay Sheet Title',
            'detents': ['medium'],
            'content': ScriptingVNode(
              tag: 'Text',
              props: const {},
              children: const ['SheetBodyContent'],
            ),
          },
        },
        children: [
          ScriptingVNode(tag: 'Text', props: const {}, children: const ['MainCanvas']),
        ],
      );

      await tester.pumpWidget(
        _wrapHost(
          brightness: Brightness.light,
          child: SingleChildScrollView(
            child: ScriptingVNodeRenderer(
              node: sheetNode,
              engine: engine,
              tier: GrassBagGlassTier.solid,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byType(OverlayPortal), findsOneWidget);
      final sheetWidget = tester.widget<ScriptingInteractiveSheet>(
        find.byType(ScriptingInteractiveSheet),
      );
      expect(sheetWidget.bounded, isTrue);
      expect(sheetWidget.overlayMode, isTrue);
      expect(find.text('Overlay Sheet Title'), findsOneWidget);
      expect(find.text('SheetBodyContent'), findsOneWidget);
    });

    testWidgets('5b. NavigationStack large title is 34pt Bold and collapses smoothly to 17pt SemiBold inline title', (tester) async {
      await tester.pumpWidget(
        _wrapHost(
          brightness: Brightness.light,
          child: ScriptingCollapsibleNavBar(
            title: 'Settings',
            displayMode: ScriptingNavTitleDisplayMode.large,
            tier: GrassBagGlassTier.solid,
            child: ListView.builder(
              itemCount: 30,
              itemBuilder: (_, i) => SizedBox(height: 52, child: Text('Item $i')),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final largeTitle = tester.widget<Text>(
        find.byKey(const ValueKey('scripting-collapsible-nav-large-title')),
      );
      expect(largeTitle.style?.fontSize, 34.0);
      expect(largeTitle.style?.fontWeight, FontWeight.w700);

      await tester.drag(find.byType(ListView), const Offset(0, -120));
      await tester.pumpAndSettle();

      final inlineTitle = tester.widget<Text>(
        find.byKey(const ValueKey('scripting-collapsible-nav-inline-title')),
      );
      expect(inlineTitle.style?.fontSize, 17.0);
      expect(inlineTitle.style?.fontWeight, FontWeight.w600);
    });
  });

  final captureDir = Platform.environment['GB_P1C_CAPTURE_DIR'];
  final phase = Platform.environment['GB_P1C_PHASE'] ?? 'after';

  testWidgets('capture P1-C visual showcase (light & dark)', (tester) async {
    if (captureDir == null || captureDir.trim().isEmpty) return;
    await tester.runAsync(_loadMacFonts);
    tester.view.physicalSize = const Size(1560, 1800);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    for (final brightness in const [Brightness.light, Brightness.dark]) {
      final mode = brightness == Brightness.dark ? 'dark' : 'light';
      final key = GlobalKey();
      final engine = _createEngine();
      await tester.pumpWidget(
        _wrapHost(
          brightness: brightness,
          child: RepaintBoundary(
            key: key,
            child: Container(
              color: GrassBagTokens.resolve(GrassBagAccent.teal, brightness).bgGrouped,
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    flex: 3,
                    child: SingleChildScrollView(
                      child: ScriptingVNodeRenderer(
                        node: _buildShowcaseVNode(),
                        engine: engine,
                        tier: GrassBagGlassTier.solid,
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  SizedBox(
                    height: 280,
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(14),
                      child: ScriptingVNodeRenderer(
                        node: _buildOverlayShowcaseVNode(),
                        engine: engine,
                        tier: GrassBagGlassTier.solid,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _capturePanel(tester, key, '$captureDir/${phase}_$mode.png');
    }
  });
}
