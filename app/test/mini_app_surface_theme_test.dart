import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/ui_adapter/mini_app_theme.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ScriptingEngine engine;
  late MiniAppHostBridge bridge;

  setUp(() {
    final pkg = createBlankScriptingTemplate();
    bridge = MiniAppHostBridge(package: pkg, persistKv: false);
    engine = ScriptingEngine(
      files: pkg.files,
      entryFile: pkg.entryFile,
      hostBindingsBuilder: bridge.buildBindings,
    );
  });

  tearDown(() {
    engine.dispose();
    bridge.dispose();
  });

  GbDeclarativeSurface makeMiniAppSurface() => GbDeclarativeSurface.miniApp(
        onChange: (_, __) {},
        onAction: (_, __) {},
        copy: (_) {},
      );

  const sampleVNode = ScriptingVNode(
    tag: 'NavigationStack',
    props: {'navigationTitle': 'Theme Test'},
    children: [
      ScriptingVNode(
        tag: 'VStack',
        props: {'spacing': 12},
        children: [
          ScriptingVNode(tag: 'Text', children: ['Hello Native Surface']),
          ScriptingVNode(
            tag: 'Picker',
            props: {
              'title': '模式',
              'options': ['标准', '紧凑'],
              'value': '标准',
              'style': 'segmented',
            },
          ),
        ],
      ),
    ],
  );

  const sampleDeclarativeDoc = <String, dynamic>{
    'type': 'column',
    'spacing': 12,
    'children': [
      {'type': 'text', 'value': '仪表盘', 'style': 'headline'},
      {
        'type': 'picker',
        'bind': 'mode',
        'label': '视图',
        'options': ['列表', '网格'],
        'style': 'segmented',
      },
      {
        'type': 'button',
        'label': '刷新',
        'style': 'primary',
        'action': {'type': 'set_state', 'target': 'tick', 'value': 1},
      },
    ],
  };

  group('Legacy protocol zero-breaking compatibility', () {
    test('GbSurfaceTree omits theme key completely when theme is null or empty', () {
      final root = GbElementNode(
        id: const GbNodeId('root'),
        kind: GbElement.page,
        children: [
          GbElementNode(
            id: const GbNodeId('root/text:0'),
            kind: GbElement.text,
            props: const {'title': 'Legacy'},
          ),
        ],
      );

      final legacy = GbSurfaceTree(root);
      expect(legacy.theme, isNull);
      expect(legacy.themePreset, isNull);
      expect(legacy.accentHex, isNull);
      expect(legacy.surfaceStyle, isNull);
      expect(legacy.colorScheme, isNull);
      expect(legacy.highContrast, isNull);
      expect(legacy.reduceMotion, isNull);
      expect(legacy.toMap(), equals(root.toWire()));
      expect(legacy.toJson(), equals(root.toWire()));
      expect(legacy.toWire(), equals(root.toWire()));
      expect(legacy.toMap().containsKey('theme'), isFalse);
      expect(jsonEncode(legacy), equals(jsonEncode(root.toWire())));
      expect(
        const StandardMessageCodec().encodeMessage(legacy.toMap()),
        isNotNull,
      );

      final emptyMeta = GbSurfaceTree(root, theme: const GbSurfaceThemeMeta());
      expect(emptyMeta.theme, isNull);
      expect(emptyMeta.toMap().containsKey('theme'), isFalse);
      expect(jsonEncode(emptyMeta), equals(jsonEncode(root.toWire())));
    });

    test('ScriptingSurface and GbDeclarativeSurface omit theme when not provided', () {
      final scriptTree = ScriptingSurface.compile(sampleVNode, engine);
      expect(scriptTree, isNotNull);
      expect(scriptTree!.theme, isNull);
      expect(scriptTree.toMap().containsKey('theme'), isFalse);
      expect(
        jsonEncode(scriptTree.toJson()),
        equals(jsonEncode(scriptTree.root.toWire())),
      );

      final declTree = makeMiniAppSurface().compile(
        sampleDeclarativeDoc,
        expression: const GbExpressionContext(state: {'mode': '列表'}),
      );
      expect(declTree, isNotNull);
      expect(declTree!.theme, isNull);
      expect(declTree.toMap().containsKey('theme'), isFalse);
      expect(
        jsonEncode(declTree.toJson()),
        equals(jsonEncode(declTree.root.toWire())),
      );
    });

    test('GbSurfaceTree rejects malformed theme metadata', () {
      final root = GbElementNode(
        id: const GbNodeId('root'),
        kind: GbElement.page,
      );
      expect(
        () => GbSurfaceTree(
          root,
          theme: const GbSurfaceThemeMeta(accentHex: 'not-a-hex'),
        ),
        throwsFormatException,
      );
      expect(
        () => GbSurfaceTree(
          root,
          theme: const GbSurfaceThemeMeta(colorScheme: 'sepia'),
        ),
        throwsFormatException,
      );
      expect(
        () => GbSurfaceTree(
          root,
          theme: const GbSurfaceThemeMeta(themePreset: ''),
        ),
        throwsFormatException,
      );
    });
  });

  group('Default liquidGlass & solidNative theme passthrough', () {
    test('ScriptingSurface passes liquidGlass with custom accentHex cleanly', () {
      const config = MiniAppThemeConfig(
        preset: MiniAppThemePreset.liquidGlass,
        accentColor: '#ff6b35',
        colorScheme: MiniAppColorSchemePreference.light,
      );

      final tree = ScriptingSurface.compile(
        sampleVNode,
        engine,
        themeConfig: config,
      );
      expect(tree, isNotNull);
      expect(tree!.themePreset, 'liquidGlass');
      expect(tree.accentHex, '#FF6B35');
      expect(tree.surfaceStyle, 'liquidGlass');
      expect(tree.colorScheme, 'light');
      expect(tree.highContrast, isNull);
      expect(tree.reduceMotion, isNull);

      final wire = tree.toMap();
      expect(wire['theme'], {
        'preset': 'liquidGlass',
        'accentHex': '#FF6B35',
        'surfaceStyle': 'liquidGlass',
        'colorScheme': 'light',
      });
      expect(const StandardMessageCodec().encodeMessage(wire), isNotNull);
      expect(GbSurfaceThemeMeta.fromMap(wire['theme']), equals(tree.theme));

      // Existing GrassBag fallback projection still works with theme attached.
      final projected = ScriptingSurface.grassBagNode(tree);
      expect(projected.tag, 'NavigationStack');
    });

    test('ScriptingSurface passes solidNative resolved MiniAppThemeData', () {
      const config = MiniAppThemeConfig(
        preset: MiniAppThemePreset.solidNative,
        colorScheme: MiniAppColorSchemePreference.dark,
      );
      final resolved = MiniAppThemeResolver.resolve(
        config: config,
        hostBrightness: Brightness.dark,
      );

      final tree = ScriptingSurface.compile(
        sampleVNode,
        engine,
        themeConfig: config,
        themeData: resolved,
      );
      expect(tree, isNotNull);
      expect(tree!.themePreset, 'solidNative');
      expect(tree.accentHex, '#0A84FF');
      expect(tree.surfaceStyle, 'solid');
      expect(tree.colorScheme, 'dark');
      expect(tree.highContrast, isFalse);
      expect(tree.reduceMotion, isFalse);

      final wireTheme = tree.toJson()['theme'] as Map<String, Object>;
      expect(wireTheme['preset'], 'solidNative');
      expect(wireTheme['accentHex'], '#0A84FF');
      expect(wireTheme['surfaceStyle'], 'solid');
      expect(wireTheme['colorScheme'], 'dark');
    });

    test('GbDeclarativeSurface passes liquidGlass (custom accent) & solidNative', () {
      const glassConfig = MiniAppThemeConfig(
        preset: MiniAppThemePreset.liquidGlass,
        accentColor: '#2a9d8f',
      );
      final glassTree = makeMiniAppSurface().compile(
        sampleDeclarativeDoc,
        expression: const GbExpressionContext(state: {'mode': '网格'}),
        themeConfig: glassConfig,
      );
      expect(glassTree, isNotNull);
      expect(glassTree!.themePreset, 'liquidGlass');
      expect(glassTree.accentHex, '#2A9D8F');
      expect(glassTree.surfaceStyle, 'liquidGlass');
      expect(glassTree.colorScheme, 'system');
      expect(
        const StandardMessageCodec().encodeMessage(glassTree.toMap()),
        isNotNull,
      );

      const solidConfig = MiniAppThemeConfig(
        preset: MiniAppThemePreset.solidNative,
        colorScheme: MiniAppColorSchemePreference.light,
      );
      final solidResolved = MiniAppThemeResolver.resolve(
        config: solidConfig,
        hostBrightness: Brightness.light,
      );
      final solidTree = makeMiniAppSurface().compile(
        sampleDeclarativeDoc,
        expression: const GbExpressionContext(state: {'mode': '列表'}),
        themeConfig: solidConfig,
        themeData: solidResolved,
      );
      expect(solidTree, isNotNull);
      expect(solidTree!.toMap()['theme'], {
        'preset': 'solidNative',
        'accentHex': '#007AFF',
        'surfaceStyle': 'solid',
        'colorScheme': 'light',
        'highContrast': false,
        'reduceMotion': false,
      });
    });

    test('supports named GrassBag accents and shorthand hex normalization', () {
      expect(GbSurfaceThemeMeta.normalizeAccentHex('#0af'), '#00AAFF');
      expect(
        GbSurfaceThemeMeta.normalizeAccentHex('teal', isDark: false),
        matches(RegExp(r'^#[0-9A-F]{6}$')),
      );
      expect(GbSurfaceThemeMeta.normalizeAccentHex('invalid-color'), isNull);
    });
  });

  group('Custom style safe fallback guardrails', () {
    test('editorial, minimalFlat, and custom presets always fall back to Flutter', () {
      for (final preset in const [
        MiniAppThemePreset.editorial,
        MiniAppThemePreset.minimalFlat,
        MiniAppThemePreset.custom,
      ]) {
        final config = MiniAppThemeConfig(preset: preset);
        final resolved = MiniAppThemeResolver.resolve(
          config: config,
          hostBrightness: Brightness.light,
        );

        expect(
          GbSurfaceThemeMeta.canRenderNatively(config),
          isFalse,
          reason: '$preset config must trigger fallback',
        );
        expect(
          GbSurfaceThemeMeta.canRenderNatively(null, resolvedTheme: resolved),
          isFalse,
          reason: '$preset resolved theme must trigger fallback',
        );
        expect(
          ScriptingSurface.compile(sampleVNode, engine, themeConfig: config),
          isNull,
        );
        expect(
          ScriptingSurface.compile(sampleVNode, engine, themeData: resolved),
          isNull,
        );
        expect(
          makeMiniAppSurface().compile(
            sampleDeclarativeDoc,
            expression: const GbExpressionContext(state: {'mode': '列表'}),
            themeConfig: config,
          ),
          isNull,
        );
        expect(
          makeMiniAppSurface().compile(
            sampleDeclarativeDoc,
            expression: const GbExpressionContext(state: {'mode': '列表'}),
            themeData: resolved,
          ),
          isNull,
        );
      }
    });

    test('liquidGlass with custom palette or background overrides falls back safely', () {
      final fallbackConfigs = <String, MiniAppThemeConfig>{
        'lightPalette override': const MiniAppThemeConfig(
          preset: MiniAppThemePreset.liquidGlass,
          lightPalette: MiniAppPaletteOverride(surface: Color(0xFFFFF8EE)),
        ),
        'darkPalette override': const MiniAppThemeConfig(
          preset: MiniAppThemePreset.liquidGlass,
          darkPalette: MiniAppPaletteOverride(background: Color(0xFF0A0A0F)),
        ),
        'solid background on liquidGlass': const MiniAppThemeConfig(
          preset: MiniAppThemePreset.liquidGlass,
          background: MiniAppBackgroundConfig(type: MiniAppBackgroundType.solid),
        ),
        'linearGradient background': const MiniAppThemeConfig(
          preset: MiniAppThemePreset.liquidGlass,
          background: MiniAppBackgroundConfig(
            type: MiniAppBackgroundType.linearGradient,
          ),
        ),
        'ambientGradient with custom tone': const MiniAppThemeConfig(
          preset: MiniAppThemePreset.liquidGlass,
          background: MiniAppBackgroundConfig(
            type: MiniAppBackgroundType.ambientGradient,
            light: MiniAppBackgroundTone(top: Color(0xFFE0F2FE)),
          ),
        ),
        'image background': const MiniAppThemeConfig(
          preset: MiniAppThemePreset.liquidGlass,
          background: MiniAppBackgroundConfig(
            type: MiniAppBackgroundType.image,
            imageAsset: 'assets/bg.png',
          ),
        ),
        'editorial fontFamily': const MiniAppThemeConfig(
          preset: MiniAppThemePreset.liquidGlass,
          fontFamily: MiniAppFontFamily.editorial,
        ),
        'mono fontFamily': const MiniAppThemeConfig(
          preset: MiniAppThemePreset.liquidGlass,
          fontFamily: MiniAppFontFamily.mono,
        ),
        'outlined surfaceStyle': const MiniAppThemeConfig(
          preset: MiniAppThemePreset.liquidGlass,
          surfaceStyle: MiniAppSurfaceStyle.outlined,
        ),
        'extreme small radiusScale': const MiniAppThemeConfig(
          preset: MiniAppThemePreset.liquidGlass,
          radiusScale: 0.5,
        ),
        'extreme large radiusScale': const MiniAppThemeConfig(
          preset: MiniAppThemePreset.liquidGlass,
          radiusScale: 1.6,
        ),
        'custom typographyScale': const MiniAppThemeConfig(
          preset: MiniAppThemePreset.liquidGlass,
          typographyScale: 1.25,
        ),
      };

      for (final entry in fallbackConfigs.entries) {
        expect(
          GbSurfaceThemeMeta.canRenderNatively(entry.value),
          isFalse,
          reason: '${entry.key} must fall back',
        );
        expect(
          ScriptingSurface.compile(
            sampleVNode,
            engine,
            themeConfig: entry.value,
          ),
          isNull,
          reason: 'ScriptingSurface must fall back for ${entry.key}',
        );
        expect(
          makeMiniAppSurface().compile(
            sampleDeclarativeDoc,
            expression: const GbExpressionContext(state: {'mode': '列表'}),
            themeConfig: entry.value,
          ),
          isNull,
          reason: 'GbDeclarativeSurface must fall back for ${entry.key}',
        );
      }
    });

    test('VNode with ThemeProvider, ErrorBoundary, inline style Map, or surfaceStyle falls back', () {
      final unsupportedNodes = <String, ScriptingVNode>{
        'ThemeProvider tag': const ScriptingVNode(
          tag: 'ThemeProvider',
          props: {'preset': 'editorial'},
          children: [ScriptingVNode(tag: 'Text', children: ['Inner'])],
        ),
        'nested ThemeProvider tag': const ScriptingVNode(
          tag: 'VStack',
          children: [
            ScriptingVNode(
              tag: 'ThemeProvider',
              props: {'accentColor': '#FF0000'},
              children: [ScriptingVNode(tag: 'Text', children: ['Nested'])],
            ),
          ],
        ),
        'internal ThemeProvider marker': const ScriptingVNode(
          tag: 'VStack',
          props: {'__gb_theme_provider__': true},
          children: [ScriptingVNode(tag: 'Text', children: ['Marked'])],
        ),
        'ErrorBoundary tag': const ScriptingVNode(
          tag: 'ErrorBoundary',
          children: [ScriptingVNode(tag: 'Text', children: ['Protected'])],
        ),
        'internal ErrorBoundary marker': const ScriptingVNode(
          tag: 'VStack',
          props: {'__gb_error_boundary__': true},
          children: [ScriptingVNode(tag: 'Text', children: ['Marked'])],
        ),
        'inline style Map on Text': const ScriptingVNode(
          tag: 'VStack',
          children: [
            ScriptingVNode(
              tag: 'Text',
              props: {
                'style': {'color': '#FF3366', 'fontSize': 20},
              },
              children: ['Styled'],
            ),
          ],
        ),
        'inline style Map on Picker': const ScriptingVNode(
          tag: 'Picker',
          props: {
            'options': ['A', 'B'],
            'value': 'A',
            'style': {'backgroundColor': '#112233'},
          },
        ),
        'node-level surfaceStyle override': const ScriptingVNode(
          tag: 'Section',
          props: {'header': 'Card', 'surfaceStyle': 'outlined'},
          children: [ScriptingVNode(tag: 'Text', children: ['Body'])],
        ),
      };

      for (final entry in unsupportedNodes.entries) {
        expect(
          ScriptingSurface.compile(
            entry.value,
            engine,
            themeConfig: MiniAppThemeConfig.liquidGlassDefault,
          ),
          isNull,
          reason: '${entry.key} must trigger whole-page fallback',
        );
      }
    });

    test('Declarative JSON with inline style Map or surfaceStyle falls back safely', () {
      final unsupportedDocs = <String, Map<String, dynamic>>{
        'text with style Map': {
          'type': 'text',
          'value': 'Styled',
          'style': {'color': '#FF0000'},
        },
        'button with style Map': {
          'type': 'button',
          'label': 'Tap',
          'style': {'backgroundColor': '#000000'},
          'action': {'type': 'set_state', 'target': 'x', 'value': 1},
        },
        'picker with style Map': {
          'type': 'picker',
          'bind': 'mode',
          'options': ['A', 'B'],
          'style': {'borderRadius': 4},
        },
        'column with surfaceStyle': {
          'type': 'column',
          'surfaceStyle': 'outlined',
          'children': [
            {'type': 'text', 'value': 'Hello'},
          ],
        },
        'node-level theme override': {
          'type': 'column',
          'theme': {'preset': 'editorial'},
          'children': [
            {'type': 'text', 'value': 'Hello'},
          ],
        },
      };

      for (final entry in unsupportedDocs.entries) {
        expect(
          makeMiniAppSurface().compile(
            entry.value,
            expression: const GbExpressionContext(state: {'mode': 'A'}),
            themeConfig: MiniAppThemeConfig.liquidGlassDefault,
          ),
          isNull,
          reason: 'Declarative ${entry.key} must fall back',
        );
      }
    });

    test('Picker(style: segmented) string style does not falsely trigger style Map fallback', () {
      const pickerNode = ScriptingVNode(
        tag: 'VStack',
        children: [
          ScriptingVNode(
            tag: 'Picker',
            props: {
              'title': '排序',
              'options': ['时间', '名称'],
              'value': '名称',
              'style': 'segmented',
            },
          ),
        ],
      );

      final tree = ScriptingSurface.compile(
        pickerNode,
        engine,
        themeConfig: const MiniAppThemeConfig(
          preset: MiniAppThemePreset.liquidGlass,
          accentColor: '#1F5F87',
        ),
      );
      expect(tree, isNotNull);
      final picker =
          tree!.nodes.values.singleWhere((n) => n.kind == GbElement.picker);
      expect(picker.props['pickerStyle'], 'segmented');
      expect(picker.props['value'], 1);
      expect(tree.themePreset, 'liquidGlass');
      expect(tree.accentHex, '#1F5F87');

      final declTree = makeMiniAppSurface().compile(
        const {
          'type': 'picker',
          'bind': 'sort',
          'label': '排序',
          'options': ['时间', '名称'],
          'style': 'segmented',
        },
        expression: const GbExpressionContext(state: {'sort': '名称'}),
        themeConfig: const MiniAppThemeConfig(
          preset: MiniAppThemePreset.liquidGlass,
        ),
      );
      expect(declTree, isNotNull);
      final declPicker =
          declTree!.nodes.values.singleWhere((n) => n.kind == GbElement.picker);
      expect(declPicker.props['pickerStyle'], 'segmented');
    });
  });

  group('Accessibility flags passthrough', () {
    test('highContrast and reduceMotion propagate accurately to wire theme metadata', () {
      final resolvedBoth = MiniAppThemeResolver.resolve(
        config: const MiniAppThemeConfig(
          preset: MiniAppThemePreset.liquidGlass,
          accentColor: '#1F5F87',
        ),
        hostBrightness: Brightness.light,
        highContrast: true,
        reduceMotion: true,
      );

      final scriptTree = ScriptingSurface.compile(
        sampleVNode,
        engine,
        themeData: resolvedBoth,
      );
      expect(scriptTree, isNotNull);
      expect(scriptTree!.highContrast, isTrue);
      expect(scriptTree.reduceMotion, isTrue);
      // High contrast guardrail degrades effective surfaceStyle to solid.
      expect(scriptTree.surfaceStyle, 'solid');
      final scriptWireTheme = scriptTree.toMap()['theme'] as Map<String, Object>;
      expect(scriptWireTheme['highContrast'], isTrue);
      expect(scriptWireTheme['reduceMotion'], isTrue);
      expect(scriptWireTheme['surfaceStyle'], 'solid');
      expect(scriptWireTheme['preset'], 'liquidGlass');

      final resolvedMotionOnly = MiniAppThemeResolver.resolve(
        config: const MiniAppThemeConfig(
          preset: MiniAppThemePreset.liquidGlass,
        ),
        hostBrightness: Brightness.dark,
        highContrast: false,
        reduceMotion: true,
      );

      final declTree = makeMiniAppSurface().compile(
        sampleDeclarativeDoc,
        expression: const GbExpressionContext(state: {'mode': '列表'}),
        themeData: resolvedMotionOnly,
      );
      expect(declTree, isNotNull);
      expect(declTree!.highContrast, isFalse);
      expect(declTree.reduceMotion, isTrue);
      expect(declTree.colorScheme, 'dark');
      final declWireTheme = declTree.toJson()['theme'] as Map<String, Object>;
      expect(declWireTheme['highContrast'], isFalse);
      expect(declWireTheme['reduceMotion'], isTrue);
      expect(declWireTheme['colorScheme'], 'dark');
      expect(
        const StandardMessageCodec().encodeMessage(declTree.toMap()),
        isNotNull,
      );
    });

    test('partial accessibility-only GbSurfaceThemeMeta omits null fields', () {
      final tree = GbSurfaceTree(
        GbElementNode(id: const GbNodeId('root'), kind: GbElement.page),
        theme: const GbSurfaceThemeMeta(highContrast: true, reduceMotion: true),
      );
      expect(tree.toMap()['theme'], {
        'highContrast': true,
        'reduceMotion': true,
      });
    });
  });
}
