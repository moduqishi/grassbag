import 'dart:async';

import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/kernel/dsh/dsh_auth_policy.dart';
import 'package:grassbag/kernel/dsh/dsh_bundle_policy.dart';
import 'package:grassbag/kernel/dsh/dsh_provider_codec.dart';
import 'package:grassbag/kernel/dsh/dsh_schema_normalizer.dart';
import 'package:grassbag/kernel/dsh/dsh_settings_port.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/command/command_palette_registry.dart';
import 'package:grassbag/ui/command/command_palette_sheet.dart';
import 'package:grassbag/ui/features/mini_app_ide_core.dart';
import 'package:grassbag/ui/terminal/terminal_page.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xterm/xterm.dart';

class _TestAltKernelAdapter implements AgentKernelPort {
  const _TestAltKernelAdapter();

  @override
  KernelRuntimeDescriptor get descriptor => const KernelRuntimeDescriptor(
        kernelId: 'nova-core',
        displayName: 'NovaCore Runtime',
        shortName: 'NovaCore',
        versionSpec: '@acme/nova-core',
        defaultCoreVersion: '2.0.0',
        configPathHint: '~/.novacore/config.toml',
        installGuide: 'brew install novacore',
        bridgePackageName: 'nova-bridge',
        lanTokenPathHint: '~/.novacore/lan-token',
        presetPatchYamlPlaceholder: '- insert:\n    - id: nova\n',
      );

  @override
  KernelCapabilities get capabilities => const KernelCapabilities.minimal();

  @override
  KernelAuthPolicy get authPolicy => DshAuthPolicy.instance;

  @override
  KernelSettingsPort get settingsPort => DshSettingsPort.instance;

  @override
  KernelBundlePolicy get bundlePolicy => DshBundlePolicy.instance;

  @override
  SchemaNormalizerPort get schemaNormalizer => DshSchemaNormalizer.instance;

  @override
  ProviderCodecPort get providerCodec => DshProviderCodec.instance;

  @override
  InteractionKind classifyInteractionKind(String wireKind) =>
      InteractionKind.toolApproval;

  @override
  String wireKindForInteraction(InteractionKind kind) => 'approval';

  @override
  RuntimeModuleApproval? decodeRuntimeModuleApproval({
    required String interactionId,
    required String wireKind,
    required Map<String, dynamic> payload,
    String? sessionId,
    String? subagentLabel,
    String? defaultModuleName,
    String? defaultSummary,
  }) =>
      null;

  @override
  List<RuntimeDynamicModuleEntry> decodeDynamicModules(
    Map<String, dynamic> rawResponse,
  ) =>
      const [];

  @override
  String formatSavingLabel({
    required bool saving,
    required bool dirty,
    required String submitLabel,
  }) =>
      saving ? '正在写入 NovaCore…' : submitLabel;

  @override
  String formatSaveErrorTitle() => '写入 NovaCore 配置失败（修改已保留）';

  @override
  String formatDeleteEntryMessage() => '移除后将同步至 NovaCore 主机。';
}

String _collectTerminalText(Terminal terminal) {
  final buf = StringBuffer();
  for (var i = 0; i < terminal.buffer.lines.length; i++) {
    final line = terminal.buffer.lines[i].getText().trimRight();
    if (line.isNotEmpty) {
      buf.writeln(line);
    }
  }
  return buf.toString();
}

List<({String text, TextStyle? style})> _flattenLeafSpans(TextSpan root) {
  final out = <({String text, TextStyle? style})>[];
  void walk(InlineSpan span) {
    if (span is TextSpan) {
      if (span.text != null && span.text!.isNotEmpty) {
        out.add((text: span.text!, style: span.style));
      }
      final children = span.children;
      if (children != null) {
        for (final child in children) {
          walk(child);
        }
      }
    }
  }

  walk(root);
  return out;
}

bool _hasUnderline(TextStyle? style) {
  final deco = style?.decoration;
  if (deco == null) return false;
  return deco.contains(TextDecoration.underline);
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('MINI-6 · MiniAppCodeHighlightController cache & IME composing', () {
    testWidgets(
      'caches tokenized spans across selection/cursor moves and invalidates on key changes',
      (tester) async {
        late BuildContext capturedCtx;
        var brightness = Brightness.light;

        Future<void> pumpThemeHost(Brightness b) async {
          brightness = b;
          final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
          await tester.pumpWidget(
            MaterialApp(
              theme: tokens.toMaterialTheme(),
              themeAnimationDuration: Duration.zero,
              home: Builder(
                builder: (ctx) {
                  capturedCtx = ctx;
                  return const SizedBox.shrink();
                },
              ),
            ),
          );
        }

        await pumpThemeHost(Brightness.light);

        final controller = MiniAppCodeHighlightController(
          text: "const count = 42;\nreturn 'hello world';",
          fileName: 'index.tsx',
        );
        addTearDown(controller.dispose);

        const baseStyle = TextStyle(fontSize: 13, fontFamily: 'monospace');
        final first = controller.buildTextSpan(
          context: capturedCtx,
          style: baseStyle,
          withComposing: true,
        );
        expect(controller.debugHighlightBuildCount, 1);
        expect(first.toPlainText(), controller.text);

        // Moving caret or selection must hit the cache with zero re-tokenization.
        controller.selection = const TextSelection.collapsed(offset: 6);
        final second = controller.buildTextSpan(
          context: capturedCtx,
          style: baseStyle,
          withComposing: true,
        );
        expect(controller.debugHighlightBuildCount, 1);
        expect(identical(first.children, second.children), isTrue);

        controller.selection = const TextSelection(baseOffset: 0, extentOffset: 11);
        final third = controller.buildTextSpan(
          context: capturedCtx,
          style: baseStyle,
          withComposing: true,
        );
        expect(controller.debugHighlightBuildCount, 1);
        expect(identical(first.children, third.children), isTrue);

        // Changing search query invalidates cache; subsequent call hits cache.
        controller.setSearchHighlight(query: 'count', activeMatchIndex: 0);
        final withSearch1 = controller.buildTextSpan(
          context: capturedCtx,
          style: baseStyle,
          withComposing: true,
        );
        expect(controller.debugHighlightBuildCount, 2);
        final withSearch2 = controller.buildTextSpan(
          context: capturedCtx,
          style: baseStyle,
          withComposing: true,
        );
        expect(controller.debugHighlightBuildCount, 2);
        expect(identical(withSearch1.children, withSearch2.children), isTrue);

        // Changing search options / activeMatchIndex invalidates cache.
        controller.setSearchHighlight(
          query: 'count',
          caseSensitive: true,
          activeMatchIndex: 0,
        );
        controller.buildTextSpan(
          context: capturedCtx,
          style: baseStyle,
          withComposing: true,
        );
        expect(controller.debugHighlightBuildCount, 3);

        controller.setSearchHighlight(
          query: 'count',
          caseSensitive: true,
          useRegex: true,
          activeMatchIndex: 0,
        );
        controller.buildTextSpan(
          context: capturedCtx,
          style: baseStyle,
          withComposing: true,
        );
        expect(controller.debugHighlightBuildCount, 4);

        controller.setSearchHighlight(
          query: 'count',
          caseSensitive: true,
          useRegex: true,
          activeMatchIndex: 1,
        );
        controller.buildTextSpan(
          context: capturedCtx,
          style: baseStyle,
          withComposing: true,
        );
        expect(controller.debugHighlightBuildCount, 5);

        // Changing fileName invalidates cache.
        controller.setFileName('script.json');
        controller.buildTextSpan(
          context: capturedCtx,
          style: baseStyle,
          withComposing: true,
        );
        expect(controller.debugHighlightBuildCount, 6);

        // Changing baseStyle invalidates cache.
        controller.buildTextSpan(
          context: capturedCtx,
          style: baseStyle.copyWith(fontSize: 15),
          withComposing: true,
        );
        expect(controller.debugHighlightBuildCount, 7);

        // Switching theme brightness invalidates cache.
        await pumpThemeHost(Brightness.dark);
        controller.buildTextSpan(
          context: capturedCtx,
          style: baseStyle.copyWith(fontSize: 15),
          withComposing: true,
        );
        expect(controller.debugHighlightBuildCount, 8);

        // Editing text invalidates cache.
        controller.text = '{"ok": true}';
        controller.buildTextSpan(
          context: capturedCtx,
          style: baseStyle.copyWith(fontSize: 15),
          withComposing: true,
        );
        expect(controller.debugHighlightBuildCount, 9);
      },
    );

    testWidgets(
      'overlays IME composing underline across tokens without invalidating syntax cache',
      (tester) async {
        late BuildContext capturedCtx;
        final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark);
        await tester.pumpWidget(
          MaterialApp(
            theme: tokens.toMaterialTheme(),
            home: Builder(
              builder: (ctx) {
                capturedCtx = ctx;
                return const SizedBox.shrink();
              },
            ),
          ),
        );

        const source = "const msg = 'nihao';";
        final controller = MiniAppCodeHighlightController(
          text: source,
          fileName: 'index.tsx',
        );
        addTearDown(controller.dispose);

        const baseStyle = TextStyle(fontSize: 13, fontFamily: 'monospace');

        // Active IME composing inside a string literal token ('nihao')
        final startInside = source.indexOf('nihao');
        final endInside = startInside + 'nihao'.length;
        controller.value = TextEditingValue(
          text: source,
          selection: TextSelection.collapsed(offset: endInside),
          composing: TextRange(start: startInside, end: endInside),
        );

        final composingSpan = controller.buildTextSpan(
          context: capturedCtx,
          style: baseStyle,
          withComposing: true,
        );
        expect(controller.debugHighlightBuildCount, 1);
        expect(composingSpan.toPlainText(), source);

        final leaves = _flattenLeafSpans(composingSpan);
        final underlined = leaves.where((l) => _hasUnderline(l.style)).toList();
        expect(underlined.map((e) => e.text).join(), 'nihao');
        // Syntax color of the string literal must remain intact alongside underline.
        expect(underlined.single.style?.color, isNotNull);

        // Moving composing range across token boundaries ('st m') reuses cached syntax spans!
        controller.value = const TextEditingValue(
          text: source,
          selection: TextSelection.collapsed(offset: 7),
          composing: TextRange(start: 3, end: 7),
        );
        final crossTokenSpan = controller.buildTextSpan(
          context: capturedCtx,
          style: baseStyle,
          withComposing: true,
        );
        expect(controller.debugHighlightBuildCount, 1);
        expect(crossTokenSpan.toPlainText(), source);
        final crossUnderlined = _flattenLeafSpans(crossTokenSpan)
            .where((l) => _hasUnderline(l.style))
            .map((e) => e.text)
            .join();
        expect(crossUnderlined, source.substring(3, 7));

        // When withComposing is false, no underline is overlaid.
        final withoutComposing = controller.buildTextSpan(
          context: capturedCtx,
          style: baseStyle,
          withComposing: false,
        );
        expect(controller.debugHighlightBuildCount, 1);
        expect(
          _flattenLeafSpans(withoutComposing).where((l) => _hasUnderline(l.style)),
          isEmpty,
        );

        // Huge file fallback (> 60,000 chars) also preserves IME composing underline.
        final hugeSource = 'a' * 60010;
        controller.value = TextEditingValue(
          text: hugeSource,
          selection: const TextSelection.collapsed(offset: 10),
          composing: const TextRange(start: 4, end: 10),
        );
        final hugeSpan = controller.buildTextSpan(
          context: capturedCtx,
          style: baseStyle,
          withComposing: true,
        );
        expect(hugeSpan.toPlainText(), hugeSource);
        final hugeUnderlined = _flattenLeafSpans(hugeSpan)
            .where((l) => _hasUnderline(l.style))
            .map((e) => e.text)
            .join();
        expect(hugeUnderlined, 'aaaaaa');
      },
    );
  });

  group('UI-1 · CommandPaletteSheet async/sync onExecute error guard', () {
    testWidgets(
      'showCommandPaletteSheet catches sync and async onExecute errors without uncaught zone exceptions',
      (tester) async {
        final logged = <String>[];
        final prevDebugPrint = debugPrint;
        debugPrint = (String? message, {int? wrapWidth}) {
          if (message != null) logged.add(message);
        };

        final uncaughtErrors = <Object>[];

        try {
          await runZonedGuarded<Future<void>>(() async {
            late BuildContext hostCtx;
            final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);
            await tester.pumpWidget(
              MaterialApp(
                theme: tokens.toMaterialTheme(),
                home: Scaffold(
                  body: Builder(
                    builder: (ctx) {
                      hostCtx = ctx;
                      return const SizedBox.shrink();
                    },
                  ),
                ),
              ),
            );

            final registry = CommandPaletteRegistry(
              items: [
                CommandPaletteItem(
                  id: 'cmd.sync_throw',
                  title: '触发同步异常命令',
                  subtitle: 'sync error test',
                  section: CommandPaletteSection.quickActions,
                  icon: CommandPaletteIcon.terminal,
                  onExecute: () {
                    throw StateError('sync palette boom');
                  },
                ),
                CommandPaletteItem(
                  id: 'cmd.async_throw',
                  title: '触发异步异常命令',
                  subtitle: 'async error test',
                  section: CommandPaletteSection.quickActions,
                  icon: CommandPaletteIcon.settings,
                  onExecute: () async {
                    await Future<void>.delayed(const Duration(milliseconds: 5));
                    throw StateError('async palette boom');
                  },
                ),
              ],
            );

            // 1. Trigger sync-throwing command through showCommandPaletteSheet
            final future1 = showCommandPaletteSheet(
              hostCtx,
              registry: registry,
              capabilities: const CommandPaletteCapabilities(),
            );
            await tester.pumpAndSettle();
            await tester.tap(find.text('触发同步异常命令'));
            await tester.pumpAndSettle();
            final selected1 = await future1;
            expect(selected1?.id, 'cmd.sync_throw');
            expect(tester.takeException(), isNull);

            // 2. Trigger async-throwing command through showCommandPaletteSheet
            final future2 = showCommandPaletteSheet(
              hostCtx,
              registry: registry,
              capabilities: const CommandPaletteCapabilities(),
            );
            await tester.pumpAndSettle();
            await tester.tap(find.text('触发异步异常命令'));
            await tester.pump(const Duration(milliseconds: 50));
            await tester.pumpAndSettle();
            final selected2 = await future2;
            expect(selected2?.id, 'cmd.async_throw');
            expect(tester.takeException(), isNull);
          }, (error, _) {
            uncaughtErrors.add(error);
          });
        } finally {
          debugPrint = prevDebugPrint;
        }

        expect(uncaughtErrors, isEmpty);
        expect(
          logged.any((line) => line.contains('cmd.sync_throw') && line.contains('sync palette boom')),
          isTrue,
        );
        expect(
          logged.any((line) => line.contains('cmd.async_throw') && line.contains('async palette boom')),
          isTrue,
        );
      },
    );

    testWidgets(
      'embedded CommandPalettePanel catches sync and async onExecute errors without uncaught zone exceptions',
      (tester) async {
        final logged = <String>[];
        final prevDebugPrint = debugPrint;
        debugPrint = (String? message, {int? wrapWidth}) {
          if (message != null) logged.add(message);
        };

        final uncaughtErrors = <Object>[];

        try {
          await runZonedGuarded<Future<void>>(() async {
            final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark);
            final registry = CommandPaletteRegistry(
              items: [
                CommandPaletteItem(
                  id: 'panel.sync_throw',
                  title: '内嵌同步抛错',
                  section: CommandPaletteSection.quickActions,
                  icon: CommandPaletteIcon.terminal,
                  onExecute: () => throw StateError('panel sync boom'),
                ),
                CommandPaletteItem(
                  id: 'panel.async_throw',
                  title: '内嵌异步抛错',
                  section: CommandPaletteSection.quickActions,
                  icon: CommandPaletteIcon.settings,
                  onExecute: () async {
                    await Future<void>.delayed(const Duration(milliseconds: 5));
                    throw StateError('panel async boom');
                  },
                ),
              ],
            );

            await tester.pumpWidget(
              MaterialApp(
                theme: tokens.toMaterialTheme(),
                home: Scaffold(
                  body: Center(
                    child: SizedBox(
                      width: 560,
                      height: 460,
                      child: CommandPalettePanel(
                        registry: registry,
                        capabilities: const CommandPaletteCapabilities(),
                      ),
                    ),
                  ),
                ),
              ),
            );
            await tester.pumpAndSettle();

            await tester.tap(find.text('内嵌同步抛错'));
            await tester.pump();
            expect(tester.takeException(), isNull);

            await tester.tap(find.text('内嵌异步抛错'));
            await tester.pump(const Duration(milliseconds: 50));
            expect(tester.takeException(), isNull);
          }, (error, _) {
            uncaughtErrors.add(error);
          });
        } finally {
          debugPrint = prevDebugPrint;
        }

        expect(uncaughtErrors, isEmpty);
        expect(
          logged.any((line) => line.contains('panel.sync_throw') && line.contains('panel sync boom')),
          isTrue,
        );
        expect(
          logged.any((line) => line.contains('panel.async_throw') && line.contains('panel async boom')),
          isTrue,
        );
      },
    );
  });

  group('UI-2 · TerminalPage kernel decoupling & _tabPulseCurve disposal', () {
    testWidgets(
      'TerminalPage injects active kernel effectiveShortName with zero hardcoded DSH copy and disposes cleanly',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
        final container = ProviderContainer();
        addTearDown(container.dispose);

        try {
          final ctrl = container.read(appProvider.notifier);
          ctrl.state = ctrl.state.copyWith(
            kernel: const _TestAltKernelAdapter(),
          );

          final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark);
          await tester.pumpWidget(
            UncontrolledProviderScope(
              container: container,
              child: MaterialApp(
                theme: tokens.toMaterialTheme(),
                home: const TerminalPage(),
              ),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 200));

          final view = tester.widget<TerminalView>(find.byType(TerminalView));
          final bootText = _collectTerminalText(view.terminal);
          expect(bootText, contains('当前尚未连接到运行中的本机 NovaCore 主机。'));
          expect(bootText.contains('DSH'), isFalse);

          // Execute a simulated command and verify dynamic kernel shortName injection.
          view.terminal.onOutput?.call('whoami\n');
          await tester.pump();
          final afterCmdText = _collectTerminalText(view.terminal);
          expect(
            afterCmdText,
            contains('当前未连接运行中的 NovaCore 主机 PTY，无法执行: whoami'),
          );
          expect(afterCmdText.contains('DSH'), isFalse);

          // Unmount TerminalPage to ensure _tabPulseCurve & _tabPulseCtrl dispose cleanly without leaks.
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(milliseconds: 250));
          expect(tester.takeException(), isNull);
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );

    testWidgets(
      'TerminalPage preserves default DSH shortName under default kernel and disposes cleanly',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
        final container = ProviderContainer();
        addTearDown(container.dispose);

        try {
          final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);
          await tester.pumpWidget(
            UncontrolledProviderScope(
              container: container,
              child: MaterialApp(
                theme: tokens.toMaterialTheme(),
                home: const TerminalPage(),
              ),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 200));

          final view = tester.widget<TerminalView>(find.byType(TerminalView));
          final bootText = _collectTerminalText(view.terminal);
          expect(bootText, contains('当前尚未连接到运行中的本机 DSH 主机。'));

          view.terminal.onOutput?.call('pwd\n');
          await tester.pump();
          final afterCmdText = _collectTerminalText(view.terminal);
          expect(
            afterCmdText,
            contains('当前未连接运行中的 DSH 主机 PTY，无法执行: pwd'),
          );

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(milliseconds: 250));
          expect(tester.takeException(), isNull);
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );
  });
}
