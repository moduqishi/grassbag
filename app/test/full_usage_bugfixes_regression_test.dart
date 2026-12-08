import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/services/native_bridge.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/composer_bar.dart';
import 'package:grassbag/ui/chat/latex_math_view.dart';
import 'package:grassbag/ui/common/archive_preview_utils.dart';
import 'package:grassbag/ui/sdui/schemastery_form.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  final lightTheme =
      GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme();

  group('LaTeX matrix closing, color case-insensitivity & recursion cap', () {
    testWidgets('renders matrix followed by trailing terms and named colors cleanly',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: lightTheme,
          home: Scaffold(
            body: Column(
              children: const [
                GrassBagLatexMath(
                  latex: r'\begin{pmatrix} a & b \\ c & d \end{pmatrix} + X = \textcolor{BrickRed}{Y} + \textcolor{RoyalBlue}{Z} + \textcolor{ForestGreen}{W}',
                  isDisplay: true,
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.textContaining('X'), findsWidgets);
      expect(find.textContaining('Y'), findsWidgets);
    });

    testWidgets('caps pathological nested fractions without stack overflow', (tester) async {
      var nested = 'x';
      for (var i = 0; i < 60; i++) {
        nested = '\\frac{$nested}{2}';
      }
      await tester.pumpWidget(
        MaterialApp(
          theme: lightTheme,
          home: Scaffold(
            body: GrassBagLatexMath(
              latex: nested,
              isDisplay: true,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
    });
  });

  group('CJK Pinyin IME mention trigger detection', () {
    test('preserves @ and / popover while Pinyin composing contains spaces or apostrophes', () {
      const text = '请查看 @wen jian';
      // Pinyin IME marks "wen jian" (indices 5..13) as active composing region.
      final active = ChatComposerDock.detectActiveMentionTrigger(
        text,
        text.length,
        composing: const TextRange(start: 5, end: 13),
      );
      expect(active, isNotNull);
      expect(active!.trigger, '@');
      expect(active.query, 'wenjian');

      const apostropheText = "/xi'an";
      final slashActive = ChatComposerDock.detectActiveMentionTrigger(
        apostropheText,
        apostropheText.length,
        composing: const TextRange(start: 1, end: 6),
      );
      expect(slashActive, isNotNull);
      expect(slashActive!.trigger, '/');
      expect(slashActive.query, 'xian');

      // Once IME commits (no active composing), an actual space closes the trigger cleanly.
      final committedWithSpace = ChatComposerDock.detectActiveMentionTrigger(
        text,
        text.length,
      );
      expect(committedWithSpace, isNull);
    });
  });

  group('Non-Android vault persistence & smart text decoding', () {
    test('persists secrets on macOS/iOS via GrassBagStorage automatically', () async {
      SharedPreferences.setMockInitialValues({});
      final prevPlatform = debugDefaultTargetPlatformOverride;
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        final bridge = GrassBagNativeBridge.instance;
        expect(bridge.isAndroidNative, isFalse);
        await bridge.putSecret('host_token_mac', 'sec-token-123');
        await bridge.putSecret('host_cookie_mac', 'dsh-auth=xyz');
        expect(await bridge.getSecret('host_token_mac'), 'sec-token-123');
        final batch = await bridge.getSecretsBatch(['host_token_mac', 'host_cookie_mac', 'missing']);
        expect(batch['host_token_mac'], 'sec-token-123');
        expect(batch['host_cookie_mac'], 'dsh-auth=xyz');
        expect(batch['missing'], isNull);

        await bridge.deleteSecret('host_token_mac');
        expect(await bridge.getSecret('host_token_mac'), isNull);

        final picked = await bridge.pickAttachment();
        expect(picked, isNotNull);
        expect(picked!.error, isNotNull);
        expect(picked.error, isNotEmpty);
      } finally {
        debugDefaultTargetPlatformOverride = prevPlatform;
      }
    });

    test('decodes BOM-less UTF-16LE/BE and Latin-1 bytes cleanly', () {
      // BOM-less UTF-16LE for "Hello World\n"
      const sample = 'Hello World\n';
      final utf16Le = Uint8List(sample.length * 2);
      final utf16Be = Uint8List(sample.length * 2);
      for (var i = 0; i < sample.length; i++) {
        final cu = sample.codeUnitAt(i);
        utf16Le[i * 2] = cu & 0xFF;
        utf16Le[i * 2 + 1] = (cu >> 8) & 0xFF;
        utf16Be[i * 2] = (cu >> 8) & 0xFF;
        utf16Be[i * 2 + 1] = cu & 0xFF;
      }
      expect(looksLikeBinaryBytesSmart(utf16Le), isFalse);
      expect(looksLikeBinaryBytesSmart(utf16Be), isFalse);
      expect(decodeTextBytesSmart(utf16Le), sample);
      expect(decodeTextBytesSmart(utf16Be), sample);

      // High-density Latin-1 bytes (e.g. café / © / ±)
      final latinBytes = Uint8List.fromList(latin1.encode('café © 2026 ± 1°C - résumé'));
      expect(decodeTextBytesSmart(latinBytes), 'café © 2026 ± 1°C - résumé');
    });
  });

  group('SchemasteryForm raw dynamic Map oneOf safety', () {
    testWidgets('renders oneOf with untyped Map<dynamic, dynamic> variants without TypeError',
        (tester) async {
      final rawUntypedSchema = <String, dynamic>{
        'type': 'object',
        'properties': <dynamic, dynamic>{
          'transportCfg': <dynamic, dynamic>{
            'type': 'oneOf',
            'title': '传输配置',
            'variants': <dynamic>[
              <dynamic, dynamic>{
                'type': 'object',
                'properties': <dynamic, dynamic>{
                  'transport': <dynamic, dynamic>{
                    'type': 'const',
                    'constValue': 'stdio',
                  },
                  'command': <dynamic, dynamic>{
                    'type': 'string',
                    'default': 'npx',
                  },
                },
              },
              <dynamic, dynamic>{
                'type': 'object',
                'properties': <dynamic, dynamic>{
                  'transport': <dynamic, dynamic>{
                    'type': 'const',
                    'constValue': 'streamable-http',
                  },
                  'url': <dynamic, dynamic>{
                    'type': 'string',
                    'default': 'https://example.com/mcp',
                  },
                },
              },
            ],
          },
        },
      };

      final normalized = normalizeSchemasteryToJsonSchema(rawUntypedSchema);
      Map<String, dynamic>? submitted;
      await tester.pumpWidget(
        MaterialApp(
          theme: lightTheme,
          home: Scaffold(
            body: SingleChildScrollView(
              child: SchemasteryForm(
                schema: normalized,
                initialValues: const <String, dynamic>{},
                tier: GrassBagGlassTier.solid,
                onSubmit: (val) async {
                  submitted = val;
                  return null;
                },
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text('本地命令 (stdio)'), findsOneWidget);
      expect(find.text('远程 HTTP (Streamable)'), findsOneWidget);

      await tester.tap(find.text('远程 HTTP (Streamable)'));
      await tester.pump();
      expect(tester.takeException(), isNull);

      await tester.tap(find.textContaining('保存配置'));
      await tester.pump();
      expect(submitted?['transportCfg']?['transport'], 'streamable-http');
    });
  });
}
