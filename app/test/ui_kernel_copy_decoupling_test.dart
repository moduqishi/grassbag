import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/kernel/dsh/dsh_auth_policy.dart';
import 'package:grassbag/kernel/dsh/dsh_bundle_policy.dart';
import 'package:grassbag/kernel/dsh/dsh_provider_codec.dart';
import 'package:grassbag/kernel/dsh/dsh_schema_normalizer.dart';
import 'package:grassbag/kernel/dsh/dsh_settings_port.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/state/default_fixtures.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/remote_host_connect_card.dart';
import 'package:grassbag/ui/onboarding/launch_splash_overlay.dart';
import 'package:grassbag/ui/settings/dsh_dynamic_sections.dart';
import 'package:grassbag/ui/web/official_web_page.dart';
import 'package:grassbag/ui_adapter/mini_app_permissions.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Custom non-DSH kernel used to verify that R7-U1 target widgets render dynamic
/// kernel identity with zero hardcoded DSH / DeepSeek Harness user-facing copy.
class _TestNovaKernelAdapter implements AgentKernelPort {
  const _TestNovaKernelAdapter();

  @override
  KernelRuntimeDescriptor get descriptor => const KernelRuntimeDescriptor(
        kernelId: 'nova',
        displayName: 'Nova Agent Runtime',
        shortName: 'NovaCore',
        versionSpec: '@acme/nova-core',
        defaultCoreVersion: '2.4.0',
        configPathHint: '~/.nova/config.toml',
        installGuide: 'brew install nova',
        bridgePackageName: 'nova-bridge',
        lanTokenPathHint: '~/.nova/lan-token',
        presetPatchYamlPlaceholder: '- insert:\n    - id: nova-preset\n',
        accountDisplayName: 'NovaCloud',
        desktopAppDisplayName: 'Nova Studio',
        cliBinaryName: 'nova',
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

const List<String> _kR7U1TargetFiles = <String>[
  'lib/ui/settings/dsh_dynamic_sections.dart',
  'lib/ui/settings/dsh_settings_surface.dart',
  'lib/ui/settings/dsh_settings_sheets.dart',
  'lib/ui/chat/composer_bar.dart',
  'lib/state/default_fixtures.dart',
  'lib/ui/web/official_web_page.dart',
  'lib/ui/web/remote_web_login_page.dart',
  'lib/ui/onboarding/launch_splash_overlay.dart',
  'lib/ui/common/remote_host_connect_card.dart',
  'lib/ui_adapter/mini_app_permissions.dart',
];

/// Exact, non-user-facing protocol/package/CLI literals explicitly allowed in R7-U1 files.
const Map<String, Set<String>> _kAllowedNonUiLiterals = <String, Set<String>>{
  'lib/state/default_fixtures.dart': <String>{
    '@grassbag/dsh-gbridge',
    '连接助手 (dsh-gbridge)',
    '@dsh/plugin-web-search',
    '@dsh/plugin-office-preview',
    '@dsh/plugin-git-worktree',
  },
  'lib/ui/web/official_web_page.dart': <String>{
    r'grassbag-dsh-webui-${++_iframeSeq}',
  },
  'lib/ui/common/remote_host_connect_card.dart': <String>{
    r'dsh plugin add $kOfficialGbridgeAcceleratedUrl',
  },
  'lib/ui_adapter/mini_app_permissions.dart': <String>{
    'dsh',
  },
};

final List<RegExp> _kForbiddenUserCopyPatterns = <RegExp>[
  RegExp(r'DeepSeek\s+Harness', caseSensitive: false),
  RegExp(r'\bDSH\b'),
  RegExp(r'帮助改进\s*DeepSeek'),
  RegExp(r'登录\s*DeepSeek'),
  RegExp(r'\bdsh\s+web\b', caseSensitive: false),
  RegExp(r'\bdsh\s+cli\b', caseSensitive: false),
];

String _readAppFile(String relPath) {
  final direct = File(relPath);
  if (direct.existsSync()) return direct.readAsStringSync();
  final fromRepoRoot = File('app/$relPath');
  if (fromRepoRoot.existsSync()) return fromRepoRoot.readAsStringSync();
  throw StateError('Unable to locate $relPath from ${Directory.current.path}');
}

typedef _ExtractedLiteral = ({int line, String value, bool isDirective});

/// Lexes Dart source to extract string literals while skipping line/block comments
/// and marking `import` / `export` / `part` / `part of` directive strings.
List<_ExtractedLiteral> _extractDartStringLiterals(String source) {
  final out = <_ExtractedLiteral>[];
  var i = 0;
  var line = 1;
  final n = source.length;

  bool isDirectivePrefix(int startOffset) {
    final lineStart = source.lastIndexOf('\n', startOffset > 0 ? startOffset - 1 : 0) + 1;
    final prefix = source.substring(lineStart, startOffset).trimLeft();
    return prefix.startsWith('import ') ||
        prefix.startsWith('export ') ||
        prefix.startsWith('part ') ||
        prefix.startsWith('part of ');
  }

  while (i < n) {
    final ch = source[i];
    final next = i + 1 < n ? source[i + 1] : '';

    if (ch == '\n') {
      line++;
      i++;
      continue;
    }

    // Line comment
    if (ch == '/' && next == '/') {
      i += 2;
      while (i < n && source[i] != '\n') {
        i++;
      }
      continue;
    }

    // Block comment
    if (ch == '/' && next == '*') {
      i += 2;
      while (i < n) {
        if (source[i] == '\n') line++;
        if (source[i] == '*' && i + 1 < n && source[i + 1] == '/') {
          i += 2;
          break;
        }
        i++;
      }
      continue;
    }

    // Raw string prefix `r'...'` / `r"..."` / `r'''...'''` / `r"""..."""`
    var isRaw = false;
    var startIdx = i;
    if (ch == 'r' && (next == "'" || next == '"')) {
      final prev = i > 0 ? source[i - 1] : ' ';
      final isWordChar = RegExp(r'[A-Za-z0-9_$]').hasMatch(prev);
      if (!isWordChar) {
        isRaw = true;
        i++;
      }
    }

    final q = i < n ? source[i] : '';
    if (q == "'" || q == '"') {
      final litLine = line;
      final isDirective = isDirectivePrefix(startIdx);
      final isTriple = i + 2 < n && source[i + 1] == q && source[i + 2] == q;
      final delim = isTriple ? '$q$q$q' : q;
      i += delim.length;
      final buf = StringBuffer();
      while (i < n) {
        if (isTriple) {
          if (i + 2 < n && source[i] == q && source[i + 1] == q && source[i + 2] == q) {
            i += 3;
            break;
          }
        } else if (source[i] == q) {
          i++;
          break;
        }
        if (!isRaw && source[i] == '\\' && i + 1 < n) {
          buf.write(source[i]);
          buf.write(source[i + 1]);
          if (source[i + 1] == '\n') line++;
          i += 2;
          continue;
        }
        if (source[i] == '\n') line++;
        buf.write(source[i]);
        i++;
      }
      out.add((line: litLine, value: buf.toString(), isDirective: isDirective));
      continue;
    }

    i++;
  }

  return out;
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('R7-U1 Static Guard · 10 target Dart files contain zero hardcoded user-visible DSH copy', () {
    test('static string literal scan finds zero hardcoded DSH / DeepSeek Harness user copy', () {
      final violations = <String>[];

      for (final relPath in _kR7U1TargetFiles) {
        final src = _readAppFile(relPath);
        final allowed = _kAllowedNonUiLiterals[relPath] ?? const <String>{};
        final literals = _extractDartStringLiterals(src);

        for (final lit in literals) {
          if (lit.isDirective) continue;
          if (allowed.contains(lit.value)) continue;

          for (final pattern in _kForbiddenUserCopyPatterns) {
            if (pattern.hasMatch(lit.value)) {
              final snippet = lit.value.replaceAll('\n', r'\n');
              violations.add(
                '$relPath:${lit.line} matched ${pattern.pattern} in literal "$snippet"',
              );
              break;
            }
          }
        }
      }

      expect(
        violations,
        isEmpty,
        reason: 'Found hardcoded user-visible DSH / DeepSeek Harness copy:\n${violations.join('\n')}',
      );
    });
  });

  group('R7-U1 Runtime & Widget Contracts', () {
    test('default_fixtures & mini_app_permissions expose kernel-agnostic copy while preserving protocol aliases', () {
      for (final entry in kDefaultMarketPlugins) {
        expect(entry.author.contains('DSH'), isFalse);
        expect(entry.desc.contains('DSH'), isFalse);
      }

      for (final surface in kDefaultSduiSurfaces) {
        expect(surface.title.contains('DSH'), isFalse);
        expect((surface.subtitle ?? '').contains('DSH'), isFalse);
      }

      for (final viewId in const ['host-diagnostics', 'exp-stats', 'exp-forge']) {
        final view = buildFallbackSduiView(
          viewId,
          hostName: 'TestHost',
          dshVersion: '1.0.0',
          bridgeVersion: '0.1.0',
          activeSlot: 'a',
          executorMode: 'direct',
          endpointsCount: 12,
          sessionsCount: 3,
        );
        expect(view.title.contains('DSH'), isFalse);
        expect((view.subtitle ?? '').contains('DSH'), isFalse);
        expect(view.root.toString().contains('DSH'), isFalse);
      }

      for (final perm in GbMiniAppPermission.values) {
        expect(perm.label.contains('DSH'), isFalse);
        expect(perm.description.contains('DSH'), isFalse);
        expect(perm.label.toLowerCase().contains('deepseek harness'), isFalse);
        expect(perm.description.toLowerCase().contains('deepseek harness'), isFalse);
      }
      // Protocol compatibility: legacy manifest permission alias `'dsh'` still resolves.
      expect(GbMiniAppPermission.fromId('dsh'), GbMiniAppPermission.hostRpc);

      // Shared desktop GUI AI prompt is kernel-agnostic while CLI command constant stays intact.
      expect(RemoteHostConnectCard.desktopGuiPrompt.contains('DSH'), isFalse);
      expect(
        RemoteHostConnectCard.desktopGuiPrompt.toLowerCase().contains('deepseek harness'),
        isFalse,
      );
      expect(
        RemoteHostConnectCard.desktopGuiPrompt.toLowerCase().contains('dsh web'),
        isFalse,
      );
      expect(
        RemoteHostConnectCard.acceleratedInstallCommand,
        startsWith('dsh plugin add '),
      );
    });

    testWidgets(
      'settings views, pairing card, splash overlay, and web page render active kernel copy dynamically',
      (tester) async {
        final container = ProviderContainer();
        addTearDown(container.dispose);

        final ctrl = container.read(appProvider.notifier);
        ctrl.state = ctrl.state.copyWith(
          kernel: const _TestNovaKernelAdapter(),
          connectionPhase: ConnectionPhase.disconnected,
          onboardingCompleted: false,
          plugins: const <PluginItem>[],
          mcpServers: const <McpServerItem>[],
          dshNamespaces: const <DshSettingsNamespace>[],
        );

        final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);

        // 1. Settings views (General, Web Search, Agent Runtime, MCP, Plugins)
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: tokens.toMaterialTheme(),
              home: const Scaffold(
                body: SingleChildScrollView(
                  child: Column(
                    children: [
                      DshGeneralSettingsView(),
                      DshWebSearchSettingsView(),
                      DshAgentRuntimeSettingsView(),
                      DshMcpSettingsView(),
                      DshPluginsSettingsView(),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.textContaining('NovaCore'), findsWidgets);
        expect(find.textContaining('DSH'), findsNothing);
        expect(find.textContaining('DeepSeek'), findsNothing);

        // 2. RemoteHostConnectCard preparation guide tabs & steps
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: tokens.toMaterialTheme(),
              home: const Scaffold(
                body: SingleChildScrollView(
                  child: RemoteHostConnectCard(
                    initiallyShowGuide: true,
                    autoScanLan: false,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.text('我用 NovaCore Desktop'), findsOneWidget);
        expect(find.text('我已运行 nova web'), findsOneWidget);
        expect(find.textContaining('NovaCore Desktop'), findsWidgets);
        expect(find.textContaining('DSH'), findsNothing);

        // 3. OfficialWebPage fallback surface
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: tokens.toMaterialTheme(),
              home: const OfficialWebPage(initialUrl: 'http://127.0.0.1:3080'),
            ),
          ),
        );
        await tester.pump();

        expect(find.text('官方 NovaCore 网页界面'), findsOneWidget);
        expect(find.textContaining('DSH'), findsNothing);

        // 4. GrassBagAppGate splash overlay tagline & watermark
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: tokens.toMaterialTheme(),
              home: const GrassBagAppGate(skipLaunchAnimation: false),
            ),
          ),
        );
        await tester.pump();

        expect(find.text('把 Nova Studio 装进口袋'), findsOneWidget);
        expect(find.text('Nova Studio Mobile'), findsOneWidget);
        expect(find.textContaining('DeepSeek Harness'), findsNothing);
        expect(find.textContaining('DSH'), findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 5));
        expect(tester.takeException(), isNull);
      },
    );
  });
}
