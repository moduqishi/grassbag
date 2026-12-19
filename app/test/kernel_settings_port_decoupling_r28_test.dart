import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/kernel/agent_kernel_port.dart';
import 'package:grassbag/kernel/dsh/dsh_settings_port.dart';
import 'package:grassbag/kernel/kernel_models.dart';

/// Custom non-DSH settings port proving that an alternative kernel can map
/// completely different wire field names through [KernelSettingsFieldCodec].
class _AltKernelSettingsPort
    implements KernelSettingsPort, KernelSettingsFieldCodec {
  const _AltKernelSettingsPort();

  @override
  String namespaceFor(SettingsDomain domain) => switch (domain) {
        SettingsDomain.permissions => 'alt-perm',
        SettingsDomain.presetRegistry => 'alt-presets',
        SettingsDomain.sessionTelemetry => 'alt-telemetry',
        SettingsDomain.webSearch => 'alt-web',
        SettingsDomain.subagent => 'alt-subagent',
        SettingsDomain.agentLoop => 'alt-loop',
        SettingsDomain.mcpManager => 'alt-mcp',
        _ => 'alt-${domain.name}',
      };

  @override
  SettingsDomain? domainForNamespace(String namespaceId) => null;

  @override
  String dynamicOptionKey(SettingsDomain domain, String fieldKey) =>
      '${namespaceFor(domain)}.$fieldKey';

  @override
  List<String> get conversationSectionNamespaces => const [];

  @override
  List<String> get agentRuntimeSectionNamespaces =>
      const ['alt-subagent', 'alt-loop'];

  @override
  bool isModelProviderNamespace(String namespaceId) => false;

  @override
  bool isWebExtensionNamespace(String namespaceId) =>
      namespaceId.startsWith('alt-web-');

  @override
  bool requiresLiveDomainHydration(String namespaceId) => false;

  @override
  SettingsNamespaceCategory classifyNamespaceCategory(String namespaceId) =>
      SettingsNamespaceCategory.general;

  @override
  String formatMcpPluginDisabledHint() => '请先启用 alt-mcp 插件。';

  @override
  String readWebSearchProvider(Map<String, dynamic>? namespaceValue) =>
      namespaceValue?['engine']?.toString().trim() ?? '';

  @override
  int? readSubagentMaxDepth(Map<String, dynamic>? namespaceValue) =>
      namespaceValue?['recursionLimit'] as int?;

  @override
  int? readMaxParallelToolCalls(Map<String, dynamic>? namespaceValue) =>
      namespaceValue?['concurrency'] as int?;

  @override
  int readConfiguredMcpServerCount(Map<String, dynamic>? namespaceValue) {
    final endpoints = namespaceValue?['endpoints'];
    return endpoints is List ? endpoints.length : 0;
  }

  @override
  bool readSessionTelemetryEnabled(Map<String, dynamic>? namespaceValue) =>
      namespaceValue?['telemetryOptIn'] == true;

  @override
  Map<String, dynamic> buildSessionTelemetryTogglePatch(bool enabled) =>
      <String, dynamic>{'telemetryOptIn': enabled};

  @override
  String? readDefaultPermissionPreset(Map<String, dynamic>? namespaceValue) {
    final raw = namespaceValue?['defaultPolicy'];
    if (raw is! String) return null;
    final trimmed = raw.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  @override
  String get defaultPermissionPresetOptionKey =>
      dynamicOptionKey(SettingsDomain.permissions, 'defaultPolicy');

  @override
  String get defaultPresetOptionKey =>
      dynamicOptionKey(SettingsDomain.presetRegistry, 'activeProfile');
}

/// Minimal [KernelSettingsPort] that does not implement
/// [KernelSettingsFieldCodec], verifying source-compatible neutral fallbacks.
class _BareSettingsPort implements KernelSettingsPort {
  const _BareSettingsPort();

  @override
  String namespaceFor(SettingsDomain domain) => 'bare-${domain.name}';

  @override
  SettingsDomain? domainForNamespace(String namespaceId) => null;

  @override
  String dynamicOptionKey(SettingsDomain domain, String fieldKey) =>
      '${namespaceFor(domain)}.$fieldKey';

  @override
  List<String> get conversationSectionNamespaces => const [];

  @override
  List<String> get agentRuntimeSectionNamespaces => const [];

  @override
  bool isModelProviderNamespace(String namespaceId) => false;

  @override
  bool isWebExtensionNamespace(String namespaceId) => false;

  @override
  bool requiresLiveDomainHydration(String namespaceId) => false;

  @override
  SettingsNamespaceCategory classifyNamespaceCategory(String namespaceId) =>
      SettingsNamespaceCategory.general;

  @override
  String formatMcpPluginDisabledHint() => '';
}

Directory _resolveSettingsUiDir() {
  final direct = Directory('lib/ui/settings');
  if (direct.existsSync()) return direct;
  final fromRepoRoot = Directory('app/lib/ui/settings');
  if (fromRepoRoot.existsSync()) return fromRepoRoot;
  fail('Unable to locate app/lib/ui/settings directory');
}

File _resolveAppFile(String relativePath) {
  final direct = File(relativePath);
  if (direct.existsSync()) return direct;
  final fromRepoRoot = File('app/$relativePath');
  if (fromRepoRoot.existsSync()) return fromRepoRoot;
  fail('Unable to locate source file: $relativePath');
}

void main() {
  group('DshSettingsPort semantic field accessors (R28-A3)', () {
    const KernelSettingsPort port = DshSettingsPort.instance;

    test('reads web search provider cleanly with trim and null fallback', () {
      expect(port.readWebSearchProvider(null), '');
      expect(port.readWebSearchProvider(const {}), '');
      expect(
        port.readWebSearchProvider(const {'searchProvider': '  tavily  '}),
        'tavily',
      );
      expect(
        port.readWebSearchProvider(const {'searchProvider': '   '}),
        '',
      );
    });

    test('reads subagent maxDepth and agent-loop maxParallelToolCalls safely', () {
      expect(port.readSubagentMaxDepth(null), isNull);
      expect(port.readSubagentMaxDepth(const {}), isNull);
      expect(port.readSubagentMaxDepth(const {'maxDepth': 4}), 4);
      expect(port.readSubagentMaxDepth(const {'maxDepth': 3.0}), 3);
      expect(port.readSubagentMaxDepth(const {'maxDepth': ' 5 '}), 5);
      expect(port.readSubagentMaxDepth(const {'maxDepth': 'invalid'}), isNull);

      expect(port.readMaxParallelToolCalls(null), isNull);
      expect(port.readMaxParallelToolCalls(const {}), isNull);
      expect(
        port.readMaxParallelToolCalls(const {'maxParallelToolCalls': 8}),
        8,
      );
      expect(
        port.readMaxParallelToolCalls(const {'maxParallelToolCalls': '12'}),
        12,
      );
      expect(
        port.readMaxParallelToolCalls(const {'maxParallelToolCalls': 'bad'}),
        isNull,
      );
    });

    test('counts configured MCP servers from DSH servers map', () {
      expect(port.readConfiguredMcpServerCount(null), 0);
      expect(port.readConfiguredMcpServerCount(const {}), 0);
      expect(
        port.readConfiguredMcpServerCount(const {'servers': 'not-a-map'}),
        0,
      );
      expect(
        port.readConfiguredMcpServerCount(const {
          'servers': {
            'filesystem': {'command': 'npx'},
            'github': {'url': 'https://mcp.example/sse'},
          },
        }),
        2,
      );
    });

    test('reads and builds session telemetry toggle patch via DSH enabled key', () {
      expect(port.readSessionTelemetryEnabled(null), isFalse);
      expect(port.readSessionTelemetryEnabled(const {}), isFalse);
      expect(port.readSessionTelemetryEnabled(const {'enabled': false}), isFalse);
      expect(port.readSessionTelemetryEnabled(const {'enabled': 'true'}), isFalse);
      expect(port.readSessionTelemetryEnabled(const {'enabled': true}), isTrue);

      final enablePatch = port.buildSessionTelemetryTogglePatch(true);
      expect(enablePatch, equals(<String, dynamic>{'enabled': true}));
      final disablePatch = port.buildSessionTelemetryTogglePatch(false);
      expect(disablePatch, equals(<String, dynamic>{'enabled': false}));
    });

    test('reads default permission preset and resolves dynamic option keys', () {
      expect(port.readDefaultPermissionPreset(null), isNull);
      expect(port.readDefaultPermissionPreset(const {}), isNull);
      expect(
        port.readDefaultPermissionPreset(const {'defaultPreset': '   '}),
        isNull,
      );
      expect(
        port.readDefaultPermissionPreset(const {'defaultPreset': 123}),
        isNull,
      );
      expect(
        port.readDefaultPermissionPreset(
          const {'defaultPreset': ' workspace-write '},
        ),
        'workspace-write',
      );

      expect(port.defaultPermissionPresetOptionKey, 'permission.defaultPreset');
      expect(
        port.defaultPresetOptionKey,
        'agent-preset-registry.selectedDefault',
      );
    });
  });

  group('Custom KernelSettingsPort polymorphism & neutral fallbacks', () {
    test('alternative KernelSettingsFieldCodec maps non-DSH field names cleanly', () {
      const KernelSettingsPort alt = _AltKernelSettingsPort();
      expect(alt.readWebSearchProvider(const {'engine': 'brave'}), 'brave');
      expect(alt.readSubagentMaxDepth(const {'recursionLimit': 6}), 6);
      expect(alt.readMaxParallelToolCalls(const {'concurrency': 16}), 16);
      expect(
        alt.readConfiguredMcpServerCount(const {'endpoints': ['a', 'b', 'c']}),
        3,
      );
      expect(
        alt.readSessionTelemetryEnabled(const {'telemetryOptIn': true}),
        isTrue,
      );
      expect(
        alt.buildSessionTelemetryTogglePatch(true),
        equals(<String, dynamic>{'telemetryOptIn': true}),
      );
      expect(
        alt.readDefaultPermissionPreset(const {'defaultPolicy': 'readonly'}),
        'readonly',
      );
      expect(alt.defaultPermissionPresetOptionKey, 'alt-perm.defaultPolicy');
      expect(alt.defaultPresetOptionKey, 'alt-presets.activeProfile');
    });

    test('minimal KernelSettingsPort without codec keeps backward-compatible canonical fallbacks', () {
      const KernelSettingsPort bare = _BareSettingsPort();
      expect(
        bare.readWebSearchProvider(const {'searchProvider': 'tavily'}),
        'tavily',
      );
      expect(bare.readSubagentMaxDepth(const {'maxDepth': 3}), 3);
      expect(
        bare.readMaxParallelToolCalls(const {'maxParallelToolCalls': 4}),
        4,
      );
      expect(
        bare.readConfiguredMcpServerCount(const {'servers': {'a': {}}}),
        1,
      );
      expect(
        bare.readSessionTelemetryEnabled(const {'enabled': true}),
        isTrue,
      );
      expect(
        bare.buildSessionTelemetryTogglePatch(true),
        equals(<String, dynamic>{'enabled': true}),
      );
      expect(
        bare.readDefaultPermissionPreset(const {'defaultPreset': 'readonly'}),
        'readonly',
      );
      expect(
        bare.defaultPermissionPresetOptionKey,
        'bare-permissions.defaultPreset',
      );
      expect(
        bare.defaultPresetOptionKey,
        'bare-presetRegistry.selectedDefault',
      );
    });
  });

  group('R28-A3 source regression gates', () {
    test('app/lib/ui/settings/ never directly indexes DSH private settings fields or hardcoded toggle patches', () {
      final settingsDir = _resolveSettingsUiDir();
      final dartFiles = settingsDir
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));

      expect(dartFiles, isNotEmpty);

      final forbiddenPatterns = <String, RegExp>{
        'searchProvider direct index': RegExp(r'''['"]searchProvider['"]'''),
        'maxDepth direct index': RegExp(r'''['"]maxDepth['"]'''),
        'maxParallelToolCalls direct index':
            RegExp(r'''['"]maxParallelToolCalls['"]'''),
        'servers direct value index':
            RegExp(r'''\.value\s*\[\s*['"]servers['"]\s*\]'''),
        'defaultPreset literal': RegExp(r'''['"]defaultPreset['"]'''),
        'selectedDefault literal': RegExp(r'''['"]selectedDefault['"]'''),
        'enabled direct value index':
            RegExp(r'''\.value\s*\[\s*['"]enabled['"]\s*\]'''),
        'hardcoded session telemetry enabled patch':
            RegExp(r'''\{\s*['"]enabled['"]\s*:'''),
      };

      for (final file in dartFiles) {
        final content = file.readAsStringSync();
        for (final entry in forbiddenPatterns.entries) {
          expect(
            entry.value.hasMatch(content),
            isFalse,
            reason:
                '${file.path} MUST NOT directly access DSH private field (${entry.key}). '
                'Route all settings reads/patches through kernel.settingsPort.',
          );
        }
      }
    });

    test('settings UI files delegate semantic reads and patches through settingsPort', () {
      final settingsPage =
          _resolveAppFile('lib/ui/settings/settings_page.dart').readAsStringSync();
      expect(settingsPage, contains('kernel.settingsPort.readWebSearchProvider('));
      expect(settingsPage, contains('kernel.settingsPort.readSubagentMaxDepth('));
      expect(
        settingsPage,
        contains('kernel.settingsPort.readMaxParallelToolCalls('),
      );
      expect(
        settingsPage,
        contains('kernel.settingsPort.readConfiguredMcpServerCount('),
      );

      final dynamicSections =
          _resolveAppFile('lib/ui/settings/dsh_dynamic_sections.dart')
              .readAsStringSync();
      expect(
        dynamicSections,
        contains('settingsPort.readSessionTelemetryEnabled('),
      );
      expect(
        dynamicSections,
        contains('settingsPort.buildSessionTelemetryTogglePatch('),
      );

      final surface =
          _resolveAppFile('lib/ui/settings/dsh_settings_surface.dart')
              .readAsStringSync();
      expect(surface, contains('.readDefaultPermissionPreset('));
      expect(surface, contains('settingsPort.readSessionTelemetryEnabled('));
      expect(
        surface,
        contains('settingsPort.buildSessionTelemetryTogglePatch('),
      );

      final sheets =
          _resolveAppFile('lib/ui/settings/dsh_settings_sheets.dart')
              .readAsStringSync();
      expect(sheets, contains('settingsPort.defaultPermissionPresetOptionKey'));
      expect(sheets, contains('settingsPort.defaultPresetOptionKey'));
    });
  });
}
