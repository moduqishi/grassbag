import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/terminal/terminal_page.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xterm/xterm.dart';

bool _fontsLoaded = false;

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
    } catch (_) {}
  }

  Future<void> loadFamilyWithCjk(String family, List<String> paths) async {
    final loader = FontLoader(family);
    var added = 0;
    for (final path in paths) {
      final f = File(path);
      if (!f.existsSync()) continue;
      try {
        final bytes = await f.readAsBytes();
        loader.addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
        added++;
      } catch (_) {}
    }
    if (added > 0) {
      try {
        await loader.load();
      } catch (_) {}
    }
  }

  await loadSingle('HiraginoSansGB', '/System/Library/Fonts/Hiragino Sans GB.ttc');
  await loadFamilyWithCjk('Roboto', const [
    '/System/Library/Fonts/SFNS.ttf',
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  ]);
  await loadFamilyWithCjk('.AppleSystemUIFont', const [
    '/System/Library/Fonts/SFNS.ttf',
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  ]);
  await loadFamilyWithCjk('CupertinoSystemText', const [
    '/System/Library/Fonts/SFNS.ttf',
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  ]);
  await loadSingle('monospace', '/System/Library/Fonts/SFNSMono.ttf');
  await loadSingle('SF Mono', '/System/Library/Fonts/SFNSMono.ttf');
  await loadSingle('Menlo', '/System/Library/Fonts/Menlo.ttc');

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
}

Widget _buildTerminalTestApp({
  required Brightness brightness,
  GrassBagGlassTier tier = GrassBagGlassTier.frosted,
  GlobalKey? boundaryKey,
}) {
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  final baseTheme = tokens.toMaterialTheme();
  final effectiveTheme = _fontsLoaded
      ? baseTheme.copyWith(
          textTheme: baseTheme.textTheme.apply(
            fontFamilyFallback: const ['HiraginoSansGB', 'ArialUnicode'],
          ),
        )
      : baseTheme;
  final page = GlassAccessibilityScope(
    reduceTransparency: false,
    child: GrassBagGlassTierScope(
      tier: tier,
      child: const TerminalPage(),
    ),
  );
  return ProviderScope(
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: effectiveTheme,
      home: boundaryKey != null
          ? RepaintBoundary(key: boundaryKey, child: page)
          : page,
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('dev.grassbag/native_events'),
      (_) async => null,
    );
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('dev.grassbag/native_events'),
      null,
    );
  });

  group('TerminalBufferSearch unit tests', () {
    test('finds case-insensitive matches across scrollback and viewport with CJK columns', () {
      final terminal = Terminal(maxLines: 500);
      terminal.resize(80, 10);

      for (var i = 0; i < 35; i++) {
        if (i == 3) {
          terminal.write('step $i: ERROR failed to bind port 8080 (error code 98)\r\n');
        } else if (i == 18) {
          terminal.write('构建失败 Error: 端口冲突\r\n');
        } else if (i == 33) {
          terminal.write('summary: 2 error(s) detected in build\r\n');
        } else {
          terminal.write('info line $i: compiling module...\r\n');
        }
      }

      final matches = TerminalBufferSearch.findMatches(terminal, 'ERROR');
      expect(matches.length, 4);
      // Line 3 has two matches: "ERROR" and "error"
      expect(matches[0].lineIndex, 3);
      expect(matches[1].lineIndex, 3);
      expect(matches[0].startCol, lessThan(matches[1].startCol));
      expect(matches[0].endCol - matches[0].startCol, 5);

      // Line 18 has 4 CJK chars (8 cells) + space (1 cell) => "Error" starts at col 9
      expect(matches[2].lineIndex, 18);
      expect(matches[2].startCol, 9);
      expect(matches[2].endCol, 14);

      // Line 33 is inside the active viewport
      expect(matches[3].lineIndex, 33);

      // Empty query and missing term return empty list
      expect(TerminalBufferSearch.findMatches(terminal, ''), isEmpty);
      expect(TerminalBufferSearch.findMatches(terminal, 'NON_EXISTENT_TOKEN'), isEmpty);
    });

    test('stepIndex wraps forward and backward cleanly and handles empty state', () {
      expect(TerminalBufferSearch.stepIndex(-1, 0, forward: true), -1);
      expect(TerminalBufferSearch.stepIndex(0, 0, forward: false), -1);

      expect(TerminalBufferSearch.stepIndex(-1, 3, forward: true), 0);
      expect(TerminalBufferSearch.stepIndex(-1, 3, forward: false), 2);

      expect(TerminalBufferSearch.stepIndex(0, 3, forward: true), 1);
      expect(TerminalBufferSearch.stepIndex(2, 3, forward: true), 0);

      expect(TerminalBufferSearch.stepIndex(0, 3, forward: false), 2);
      expect(TerminalBufferSearch.stepIndex(2, 3, forward: false), 1);
    });
  });

  group('GrassBagStorage terminal snippets persistence', () {
    test('returns defaults when unset and persists add / edit / delete / empty list', () async {
      final defaults = await GrassBagStorage.instance.loadTerminalSnippets();
      expect(defaults.map((s) => s.command), containsAll(<String>[
        'git status',
        'git diff --stat',
        'git log -n 10 --oneline',
        'ls -la',
        'clear',
      ]));

      final custom = <TerminalCommandSnippet>[
        ...defaults,
        const TerminalCommandSnippet(
          id: 'custom_npm_test',
          label: 'npm test',
          command: 'npm test',
          autoSubmit: true,
        ),
      ];
      await GrassBagStorage.instance.saveTerminalSnippets(custom);
      final afterAdd = await GrassBagStorage.instance.loadTerminalSnippets();
      expect(afterAdd.length, defaults.length + 1);
      expect(afterAdd.last.command, 'npm test');

      final edited = afterAdd
          .map((s) => s.id == 'custom_npm_test'
              ? s.copyWith(label: 'Run Tests', command: 'npm run test:ci', autoSubmit: false)
              : s)
          .toList(growable: false);
      await GrassBagStorage.instance.saveTerminalSnippets(edited);
      final afterEdit = await GrassBagStorage.instance.loadTerminalSnippets();
      final updated = afterEdit.firstWhere((s) => s.id == 'custom_npm_test');
      expect(updated.label, 'Run Tests');
      expect(updated.command, 'npm run test:ci');
      expect(updated.autoSubmit, isFalse);

      await GrassBagStorage.instance.saveTerminalSnippets(const <TerminalCommandSnippet>[]);
      final afterClear = await GrassBagStorage.instance.loadTerminalSnippets();
      expect(afterClear, isEmpty);
    });
  });

  group('TerminalPage search & quick snippets widget tests', () {
    testWidgets(
      'floating search bar highlights scrollback matches, cycles prev/next, handles empty state, and cleans up on close',
      (tester) async {
        tester.view.physicalSize = const Size(390 * 2, 844 * 2);
        tester.view.devicePixelRatio = 2.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        await tester.pumpWidget(_buildTerminalTestApp(brightness: Brightness.dark));
        await tester.pumpAndSettle();

        final termView = tester.widget<TerminalView>(find.byType(TerminalView).first);
        final terminal = termView.terminal;
        final controller = termView.controller!;

        // Populate scrollback + current screen with multiple ERROR lines
        for (var i = 1; i <= 45; i++) {
          if (i == 5 || i == 22 || i == 42) {
            terminal.write('[line $i] ERROR: service timeout #$i\r\n');
          } else {
            terminal.write('[line $i] INFO: heartbeat ok\r\n');
          }
        }
        await tester.pump(const Duration(milliseconds: 200));

        // Open search bar via header magnifier button
        await tester.tap(find.byKey(const ValueKey('term-search-button')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('term-search-bar')), findsOneWidget);

        // Search for 'error' (case-insensitive)
        await tester.enterText(find.byKey(const ValueKey('term-search-input')), 'error');
        await tester.pumpAndSettle();

        expect(find.text('1 / 3'), findsOneWidget);
        expect(controller.highlights, isNotEmpty);

        // Next -> 2 / 3 -> 3 / 3 -> wrap to 1 / 3
        await tester.tap(find.byKey(const ValueKey('term-search-next')));
        await tester.pumpAndSettle();
        expect(find.text('2 / 3'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('term-search-next')));
        await tester.pumpAndSettle();
        expect(find.text('3 / 3'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('term-search-next')));
        await tester.pumpAndSettle();
        expect(find.text('1 / 3'), findsOneWidget);

        // Previous wraps 1 / 3 -> 3 / 3
        await tester.tap(find.byKey(const ValueKey('term-search-prev')));
        await tester.pumpAndSettle();
        expect(find.text('3 / 3'), findsOneWidget);

        // Empty result state
        await tester.enterText(find.byKey(const ValueKey('term-search-input')), 'no_such_log_xyz');
        await tester.pumpAndSettle();
        expect(find.text('0 / 0'), findsOneWidget);
        expect(controller.highlights, isEmpty);

        // Close search bar -> clears highlights and restores terminal focus
        await tester.tap(find.byKey(const ValueKey('term-search-close')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('term-search-bar')), findsNothing);
        expect(controller.highlights, isEmpty);
        expect(termView.focusNode?.hasFocus, isTrue);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 200));
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );

    testWidgets(
      'quick command snippets bar expands, adds custom snippet, persists, and sends command on tap',
      (tester) async {
        tester.view.physicalSize = const Size(390 * 2, 844 * 2);
        tester.view.devicePixelRatio = 2.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        await tester.pumpWidget(_buildTerminalTestApp(brightness: Brightness.dark));
        await tester.pumpAndSettle();

        final termView = tester.widget<TerminalView>(find.byType(TerminalView).first);
        final terminal = termView.terminal;

        // Snippets bar starts collapsed
        expect(find.byKey(const ValueKey('term-snippets-bar')), findsNothing);

        // Expand snippets bar
        await tester.tap(find.byKey(const ValueKey('term-snippets-toggle')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('term-snippets-bar')), findsOneWidget);
        expect(find.text('git status'), findsOneWidget);

        // Tap default snippet -> executes command in simulated terminal
        await tester.tap(find.byKey(const ValueKey('term-snippet-builtin_git_status')));
        await tester.pumpAndSettle();
        expect(terminal.buffer.getText(), contains('git status'));

        // Add a new custom snippet via '+' button
        await tester.tap(find.byKey(const ValueKey('term-snippets-add')));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('term-snippet-label-input')),
          'Run Tests',
        );
        await tester.enterText(
          find.byKey(const ValueKey('term-snippet-command-input')),
          'npm test',
        );
        await tester.tap(find.byKey(const ValueKey('term-snippet-save-button')));
        await tester.pumpAndSettle();

        // Verify persisted in GrassBagStorage
        final persisted = await GrassBagStorage.instance.loadTerminalSnippets();
        expect(persisted.any((s) => s.label == 'Run Tests' && s.command == 'npm test'), isTrue);

        // Collapse snippets bar
        await tester.tap(find.byKey(const ValueKey('term-snippets-toggle')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('term-snippets-bar')), findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 200));
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );

    testWidgets(
      'optional 2x light+dark demo capture when UX4_CAPTURE_PATH is set',
      (tester) async {
        final outPath = Platform.environment['UX4_CAPTURE_PATH']?.trim() ?? '';
        if (outPath.isEmpty) return;

        await tester.runAsync(_loadRealMacOsFontsIfPresent);

        const logicalSize = Size(390, 844);
        tester.view.physicalSize = logicalSize * 2;
        tester.view.devicePixelRatio = 2.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        Future<ui.Image> captureMode(Brightness brightness) async {
          SharedPreferences.setMockInitialValues(<String, Object>{});
          GrassBagStorage.instance.resetCacheForTest();
          final boundaryKey = GlobalKey();
          await tester.pumpWidget(
            _buildTerminalTestApp(
              brightness: brightness,
              tier: GrassBagGlassTier.frosted,
              boundaryKey: boundaryKey,
            ),
          );
          await tester.pumpAndSettle();

          final termView = tester.widget<TerminalView>(find.byType(TerminalView).first);
          final terminal = termView.terminal;
          terminal.write('\x1b[2J\x1b[H');
          terminal.write('\x1b[90m22:04:11 [build] Running flutter analyze...\x1b[0m\r\n');
          terminal.write('\x1b[32m22:04:13 [build] ✓ 0 analyzer issues\x1b[0m\r\n');
          terminal.write('\x1b[31m22:04:15 [ERROR] Failed to connect upstream 127.0.0.1:4173\x1b[0m\r\n');
          terminal.write('\x1b[90m22:04:16 [retry] Retrying handshake (1/3)...\x1b[0m\r\n');
          terminal.write('\x1b[33m22:04:17 [WARN] High latency detected (412ms)\x1b[0m\r\n');
          terminal.write('\x1b[31m22:04:18 [ERROR] ECONNREFUSED on worker socket\x1b[0m\r\n');
          terminal.write('\x1b[32m22:04:20 [ok] Fallback relay connected\x1b[0m\r\n');
          terminal.write('\x1b[31m22:04:22 [ERROR] Asset checksum mismatch in dist/app.js\x1b[0m\r\n');
          terminal.write('\x1b[32m~/grassbag ❯\x1b[0m ');
          await tester.pump(const Duration(milliseconds: 100));

          // Open floating search bar & search 'ERROR'
          await tester.tap(find.byKey(const ValueKey('term-search-button')));
          await tester.pumpAndSettle();
          await tester.enterText(find.byKey(const ValueKey('term-search-input')), 'ERROR');
          await tester.pumpAndSettle();
          // Jump to 2nd match so count shows "2 / 3"
          await tester.tap(find.byKey(const ValueKey('term-search-next')));
          await tester.pumpAndSettle();

          // Expand quick command snippets bar
          await tester.tap(find.byKey(const ValueKey('term-snippets-toggle')));
          await tester.pumpAndSettle();

          final boundary = boundaryKey.currentContext!.findRenderObject()!
              as RenderRepaintBoundary;
          final image = await tester.runAsync(() => boundary.toImage(pixelRatio: 2.0));
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(milliseconds: 150));
          return image!;
        }

        final lightImg = await captureMode(Brightness.light);
        final darkImg = await captureMode(Brightness.dark);

        const gap = 36;
        const pad = 36;
        final totalW = lightImg.width + darkImg.width + gap + pad * 2;
        final totalH = lightImg.height + pad * 2;

        final bytes = await tester.runAsync(() async {
          final recorder = ui.PictureRecorder();
          final canvas = Canvas(recorder);
          canvas.drawRect(
            Rect.fromLTWH(0, 0, totalW.toDouble(), totalH.toDouble()),
            Paint()..color = const Color(0xFF14171A),
          );
          canvas.drawImage(lightImg, Offset(pad.toDouble(), pad.toDouble()), Paint());
          canvas.drawImage(
            darkImg,
            Offset((pad + lightImg.width + gap).toDouble(), pad.toDouble()),
            Paint(),
          );
          final picture = recorder.endRecording();
          final combined = await picture.toImage(totalW, totalH);
          final bd = await combined.toByteData(format: ui.ImageByteFormat.png);
          combined.dispose();
          lightImg.dispose();
          darkImg.dispose();
          return bd!.buffer.asUint8List();
        });

        await tester.runAsync(() async {
          final file = File(outPath);
          await file.parent.create(recursive: true);
          await file.writeAsBytes(bytes!, flush: true);
        });
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );
  });
}
