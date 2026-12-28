import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/kernel/agent_kernel_port.dart';
import 'package:grassbag/kernel/dsh/dsh_auth_policy.dart';
import 'package:grassbag/kernel/dsh/dsh_bundle_policy.dart';
import 'package:grassbag/kernel/dsh/dsh_catalog.dart' as kernel_catalog;
import 'package:grassbag/kernel/dsh/dsh_kernel_adapter.dart';
import 'package:grassbag/kernel/dsh/dsh_miniapp_bridge_policy.dart';
import 'package:grassbag/kernel/dsh/dsh_provider_codec.dart';
import 'package:grassbag/kernel/dsh/dsh_runtime_descriptor.dart';
import 'package:grassbag/kernel/dsh/dsh_schema_normalizer.dart';
import 'package:grassbag/kernel/dsh/dsh_settings_port.dart';
import 'package:grassbag/kernel/kernel_models.dart';
import 'package:grassbag/services/diagnostics_report.dart';
import 'package:grassbag/services/native_bridge.dart';
import 'package:grassbag/state/app_state.dart'
    show
        ActiveCordisRunRequest,
        ConnectionPhase,
        DshSettingsNamespace,
        GrassBagController,
        ManagedHost,
        PluginItem,
        appProvider;
import 'package:grassbag/state/dsh_catalog.dart' as compat_catalog;
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/composer_bar.dart';
import 'package:grassbag/ui/chat/turn_process_widget.dart';
import 'package:grassbag/ui/features/plugin_detail_page.dart';
import 'package:grassbag/ui/sdui/schemastery_form.dart';
import 'package:grassbag/ui/settings/settings_page.dart';
import 'package:grassbag/ui/web/web_ssl_utils.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Minimal non-DSH mock kernel used to verify that UI components like
/// [SchemasteryForm] operate purely on [AgentKernelPort] & [FormFieldSpec] IR.
class _MockAltKernelAdapter implements AgentKernelPort {
  const _MockAltKernelAdapter();

  @override
  KernelRuntimeDescriptor get descriptor => const KernelRuntimeDescriptor(
        kernelId: 'alt-agent',
        displayName: 'Alt Agent Runtime',
        shortName: 'AltAgent',
        versionSpec: '@acme/alt-agent',
        defaultCoreVersion: '1.4.0-alt',
        configPathHint: '~/.alt-agent/config.toml',
        installGuide: 'brew install alt-agent',
        bridgePackageName: 'alt-bridge',
        lanTokenPathHint: '~/.alt-agent/lan-token',
        presetPatchYamlPlaceholder: '- insert:\n    - id: alt-preset\n',
      );

  @override
  KernelCapabilities get capabilities => const KernelCapabilities.minimal();

  @override
  KernelAuthPolicy get authPolicy => DshAuthPolicy.instance;

  @override
  KernelSettingsPort get settingsPort => const _MockAltSettingsPort();

  @override
  KernelBundlePolicy get bundlePolicy => const _MockAltBundlePolicy();

  @override
  SchemaNormalizerPort get schemaNormalizer => DshSchemaNormalizer.instance;

  @override
  ProviderCodecPort get providerCodec => DshProviderCodec.instance;

  @override
  InteractionKind classifyInteractionKind(String wireKind) =>
      wireKind == 'module_exec'
          ? InteractionKind.runtimeModuleApproval
          : InteractionKind.toolApproval;

  @override
  String wireKindForInteraction(InteractionKind kind) =>
      kind == InteractionKind.runtimeModuleApproval
          ? 'module_exec'
          : 'approval';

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
      saving ? '正在写入 AltAgent…' : submitLabel;

  @override
  String formatSaveErrorTitle() => '写入 AltAgent 配置失败（修改已保留）';

  @override
  String formatDeleteEntryMessage() => '移除后将同步至 AltAgent 主机。';
}

void main() {
  group('KernelCapabilities & DshKernelAdapter', () {
    test('KernelCapabilities exposes minimal, full, copyWith and equality', () {
      const minimal = KernelCapabilities.minimal();
      expect(minimal.streamingFollow, isTrue);
      expect(minimal.workspaceSearch, isFalse);
      expect(minimal.turnQueueSteer, isFalse);
      expect(minimal.subagentStreams, isFalse);
      expect(minimal.dynamicModules, isFalse);
      expect(minimal.schemaSettings, isFalse);
      expect(minimal.localContainer, isFalse);

      const full = KernelCapabilities.full();
      expect(full.workspaceSearch, isTrue);
      expect(full.streamingFollow, isTrue);
      expect(full.turnQueueSteer, isTrue);
      expect(full.subagentStreams, isTrue);
      expect(full.dynamicModules, isTrue);
      expect(full.schemaSettings, isTrue);
      expect(full.localContainer, isTrue);
      expect(full.toMap()['dynamicModules'], isTrue);

      final custom = minimal.copyWith(workspaceSearch: true, schemaSettings: true);
      expect(custom.workspaceSearch, isTrue);
      expect(custom.schemaSettings, isTrue);
      expect(custom.localContainer, isFalse);
      expect(custom, equals(minimal.copyWith(workspaceSearch: true, schemaSettings: true)));
    });

    test('DshKernelAdapter exposes complete DSH runtime metadata, capabilities and interaction codec', () {
      const adapter = DshKernelAdapter.instance;
      expect(adapter.descriptor, equals(kDshRuntimeDescriptor));
      expect(adapter.descriptor.kernelId, 'dsh');
      expect(adapter.descriptor.effectiveShortName, 'DSH');
      expect(adapter.defaultCoreVersion, '0.2.2-rc.5');
      expect(adapter.signInActionLabel, '重新登录 DeepSeek');
      expect(adapter.formatBootstrapCoreLabel(), 'DSH');
      expect(adapter.formatBootstrapCoreLabel('0.3.0-rc.2'), 'DSH v0.3.0-rc.2');
      expect(
        adapter.formatMacCliInstallUnsupportedMessage(),
        '仅 macOS 客户端支持本机一键安装 DSH 命令行核心',
      );
      expect(
        adapter.formatWaitingInteractionLabel(InteractionKind.runtimeModuleApproval),
        '等待确认动态扩展运行…',
      );
      expect(adapter.descriptor.configPathHint, isNotEmpty);
      expect(adapter.descriptor.configDirHint, '~/.dsh');
      expect(adapter.descriptor.effectiveLanTokenPathHint, '~/.dsh/gbridge-lan-token');
      expect(adapter.lanTokenPathHint, '~/.dsh/gbridge-lan-token');
      expect(adapter.presetPatchYamlPlaceholder, contains('@deepseek-ai/dsh-agent-preset'));
      expect(adapter.descriptor.bridgePackageName, 'dsh-gbridge');
      expect(adapter.isBridgePlugin('dsh-gbridge'), isTrue);
      expect(adapter.isBridgePlugin('@grassbag/dsh-gbridge'), isTrue);
      expect(adapter.isBridgePlugin('third-party-plugin'), isFalse);
      expect(adapter.isBridgePlugin(''), isFalse);
      expect(adapter.descriptor.stripKernelPackagePrefix('dsh-weather'), 'weather');
      expect(adapter.descriptor.stripKernelPackagePrefix('other-weather'), 'other-weather');
      expect(adapter.descriptor.installGuide, isNotEmpty);
      expect(adapter.capabilities, equals(kDshRuntimeCapabilities));
      expect(adapter.capabilities.workspaceSearch, isTrue);
      expect(adapter.capabilities.streamingFollow, isTrue);
      expect(adapter.capabilities.localContainer, isTrue);
      expect(adapter.capabilities.memoryManagement, isFalse);
      expect(adapter.capabilities.skillsManagement, isFalse);
      expect(adapter.capabilities.messagingGateway, isFalse);
      expect(adapter.capabilities.runtimeProfiles, isFalse);
      expect(adapter.capabilities.envSecretsManagement, isFalse);
      expect(adapter.capabilities.passwordAuth, isFalse);
      expect(adapter.capabilities.browserPkceAuth, isFalse);
      expect(adapter.capabilities.portalCloudAuth, isFalse);
      expect(adapter.capabilities.groupChats, isFalse);

      const AgentKernelPort altPort = _MockAltKernelAdapter();
      expect(altPort.descriptor.configDirHint, '~/.alt-agent');
      expect(altPort.defaultCoreVersion, '1.4.0-alt');
      expect(altPort.signInActionLabel, '重新登录 AltAgent');
      expect(altPort.formatBootstrapCoreLabel(), 'AltAgent');
      expect(altPort.formatBootstrapCoreLabel('2.0.0'), 'AltAgent v2.0.0');
      expect(
        altPort.formatMacCliInstallUnsupportedMessage(),
        '仅 macOS 客户端支持本机一键安装 AltAgent 命令行核心',
      );
      expect(altPort.lanTokenPathHint, '~/.alt-agent/lan-token');
      expect(altPort.presetPatchYamlPlaceholder, contains('alt-preset'));
      expect(altPort.isBridgePlugin('alt-bridge'), isTrue);
      expect(altPort.isBridgePlugin('dsh-gbridge'), isFalse);

      const minimalDescriptor = KernelRuntimeDescriptor(
        kernelId: 'bare',
        displayName: 'Bare Runtime',
        versionSpec: '@acme/bare-core@2.5.1',
        configPathHint: '~/.bare/config.json',
        installGuide: 'bare init',
      );
      expect(minimalDescriptor.effectiveDefaultCoreVersion, '2.5.1');
      expect(minimalDescriptor.signInActionLabel, '重新登录 Bare Runtime');
      expect(minimalDescriptor.effectiveLanTokenPathHint, '~/.bare/config.json');
      expect(minimalDescriptor.effectivePresetPatchYamlPlaceholder, contains('preset-my-agent'));
      expect(minimalDescriptor.isBridgePlugin('dsh-gbridge'), isFalse);

      expect(
        adapter.classifyInteractionKind('cordis_run'),
        InteractionKind.runtimeModuleApproval,
      );
      expect(
        adapter.classifyInteractionKind('user_questions'),
        InteractionKind.userQuestions,
      );
      expect(
        adapter.classifyInteractionKind('tool_approval'),
        InteractionKind.toolApproval,
      );
      expect(
        adapter.classifyInteractionKind('unknown_wire_type'),
        InteractionKind.unknown,
      );
      expect(
        adapter.wireKindForInteraction(InteractionKind.runtimeModuleApproval),
        'cordis_run',
      );

      final approval = adapter.decodeRuntimeModuleApproval(
        interactionId: 'int-9',
        wireKind: 'cordis_run',
        payload: {
          'pluginName': 'weather-widget',
          'summary': '加载实时天气卡片',
          'code': 'export default function() {}',
          'sessionId': 'sess-1',
        },
        subagentLabel: '子代理 A',
      );
      expect(approval, isNotNull);
      expect(approval!.interactionId, 'int-9');
      expect(approval.moduleName, 'weather-widget');
      expect(approval.summary, '加载实时天气卡片');
      expect(approval.codePreview, contains('export default'));
      expect(approval.sessionId, 'sess-1');
      expect(approval.subagentLabel, '子代理 A');

      expect(
        adapter.decodeRuntimeModuleApproval(
          interactionId: 'int-10',
          wireKind: 'user_questions',
          payload: const {},
        ),
        isNull,
      );

      expect(adapter.formatSaveErrorTitle(), '写入 DSH 配置失败（修改已保留）');
      expect(
        adapter.formatSavingLabel(saving: true, dirty: true, submitLabel: '保存'),
        '正在写入 DSH…',
      );
    });

    test('state/dsh_catalog.dart compatibility shell re-exports kernel/dsh/dsh_catalog.dart identically', () {
      expect(
        identical(compat_catalog.kDshNamespaceMeta, kernel_catalog.kDshNamespaceMeta),
        isTrue,
      );
      expect(
        identical(compat_catalog.kDefaultDshNamespaces, kernel_catalog.kDefaultDshNamespaces),
        isTrue,
      );
      expect(
        identical(
          compat_catalog.kDefaultProviderCredentials,
          kernel_catalog.kDefaultProviderCredentials,
        ),
        isTrue,
      );
    });
  });

  group('DshSchemaNormalizer', () {
    const normalizer = DshSchemaNormalizer.instance;

    test('normalizes Schemastery {uid, refs} graph into FormFieldSpec IR and sections', () {
      final wireGraph = <String, dynamic>{
        'uid': 100,
        'refs': {
          '10': {'type': 'const', 'value': 'light'},
          '11': {'type': 'const', 'value': 'dark'},
          '12': {
            'type': 'union',
            'list': [10, 11],
            'meta': {'default': 'dark'},
          },
          '13': {
            'type': 'number',
            'meta': {'min': 10, 'max': 22, 'step': 1, 'default': 14},
          },
          '14': {
            'type': 'string',
            'meta': {'role': 'secret', 'default': ''},
          },
          '15': {
            'type': 'string',
            'meta': {'role': 'credential-ref', 'default': 'DEEPSEEK_API_KEY'},
          },
          '16': {
            'type': 'object',
            'dict': {'maxRetries': 13},
          },
          '100': {
            'type': 'object',
            'dict': {
              'preference': 12,
              'fontSize': 13,
              'apiKey': 14,
              'apiKeyEnv': 15,
              'retry': 16,
            },
          },
        },
      };

      final spec = normalizer.normalizeToFieldSpec(wireGraph);
      expect(spec.kind, FormFieldKind.object);
      expect(spec.hasStructuredProperties, isTrue);

      final pref = spec.propertyByKey('preference');
      expect(pref, isNotNull);
      expect(pref!.title, '偏好模式');
      expect(pref.enumValues, ['light', 'dark']);
      expect(pref.labelForOption('dark'), '深色');
      expect(pref.defaultValue, 'dark');

      final fontSize = spec.propertyByKey('fontSize');
      expect(fontSize, isNotNull);
      expect(fontSize!.kind, FormFieldKind.integer);
      expect(fontSize.minimum, 10);
      expect(fontSize.maximum, 22);

      final apiKey = spec.propertyByKey('apiKey');
      expect(apiKey, isNotNull);
      expect(apiKey!.isSecret, isTrue);
      expect(apiKey.role, FormFieldRole.secret);

      final apiKeyEnv = spec.propertyByKey('apiKeyEnv');
      expect(apiKeyEnv, isNotNull);
      expect(apiKeyEnv!.role, FormFieldRole.credentialRef);

      final sections = normalizer.buildSections(spec);
      expect(sections.length, 2);
      expect(sections.first.id, '__root__');
      expect(sections.first.fields.length, 4);
      expect(sections[1].id, 'retry');
      expect(sections[1].title, '重试策略');
      expect(sections[1].pathPrefix, ['retry']);

      final projected = spec.toNormalizedSchemaMap();
      expect(projected['type'], 'object');
      expect((projected['properties'] as Map)['apiKey']['secret'], isTrue);
      expect((projected['properties'] as Map)['apiKeyEnv']['role'], 'credential-ref');
    });

    test('handles intersect + oneOf variants, altConsts, cycles, and secret-preserving mutation diff', () {
      final cyclicAndOneOf = <String, dynamic>{
        'uid': 1,
        'refs': {
          '1': {
            'type': 'intersect',
            'list': [2, 3],
          },
          '2': {
            'type': 'object',
            'dict': {'enabled': 4},
          },
          '3': {
            'type': 'union',
            'list': [5, 6],
          },
          '4': {'type': 'boolean', 'meta': {'default': true}},
          '5': {
            'type': 'object',
            'dict': {'mode': 7, 'self': 1},
          },
          '6': {
            'type': 'object',
            'dict': {'mode': 8},
          },
          '7': {'type': 'const', 'value': 'normal'},
          '8': {'type': 'const', 'value': 'always'},
        },
      };

      final spec = normalizer.normalizeToFieldSpec(cyclicAndOneOf);
      expect(spec.kind, FormFieldKind.oneOf);
      expect(spec.variants.length, 2);
      expect(spec.variants.first.propertyByKey('enabled')?.kind, FormFieldKind.boolean);
      expect(spec.variants.first.propertyByKey('mode')?.constValue, 'normal');
      expect(spec.variants.first.propertyByKey('self')?.kind, FormFieldKind.any);

      final defaultVal = spec.buildDefaultValue() as Map<String, dynamic>;
      expect(defaultVal['enabled'], isTrue);
      expect(defaultVal['mode'], 'normal');

      final ops = normalizer.computeMutationOps(
        {
          'providers': {
            'relay': {'baseURL': 'https://a.example', 'apiKey': ''},
          },
          'obsolete': true,
        },
        {
          'providers': {
            'relay': {'baseURL': 'https://b.example', 'apiKey': ''},
          },
        },
        secretPaths: const {'providers.*.apiKey'},
      );
      expect(ops.length, 2);
      expect(
        ops.any((o) =>
            o.kind == FormMutationOpKind.set &&
            o.path.join('.') == 'providers.relay.baseURL' &&
            o.value == 'https://b.example'),
        isTrue,
      );
      expect(
        ops.any((o) =>
            o.kind == FormMutationOpKind.unset && o.path.join('.') == 'obsolete'),
        isTrue,
      );

      expect(normalizer.validateDictKey('valid-key'), isNull);
      expect(normalizer.validateDictKey('__proto__'), isNotNull);
      expect(normalizer.validateDictKey('bad.key'), isNotNull);
      expect(normalizer.parseFiniteNumber('128', isInteger: true), 128);
      expect(normalizer.parseFiniteNumber('NaN', isInteger: false), isNull);
      expect(normalizer.parseFiniteNumber('Infinity', isInteger: false), isNull);
    });
  });

  group('DshProviderCodec', () {
    const codec = DshProviderCodec.instance;

    test('decodes llm-pi-ai, llm-deepseek, llm-deepseek-account and customProviders cleanly', () {
      final profiles = codec.decodeProviders(
        settingsByNamespace: {
          'llm-deepseek': {
            'baseURL': 'https://api.deepseek.com',
            'apiKeyEnv': 'DEEPSEEK_API_KEY',
          },
          'llm-pi-ai': {
            'providers': {
              'openai': {
                'displayName': 'OpenAI Enterprise',
                'api': 'openai-responses',
                'baseURL': 'https://proxy.example/v1',
                'modelOverrides': {
                  'gpt-5': {
                    'name': 'GPT-5 Turbo',
                    'contextWindow': 256000,
                    'maxTokens': 16384,
                    'reasoningEfforts': {'off': null, 'high': 'high'},
                    'input': ['text', 'image'],
                  },
                },
              },
              'my-relay': {
                'displayName': 'My Relay',
                'api': 'openai-completions',
                'baseURL': 'http://127.0.0.1:8080/v1',
                'models': [
                  {
                    'id': 'qwen-3',
                    'name': 'Qwen 3',
                    'contextWindow': 131072,
                    'reasoningEfforts': false,
                    'input': ['text'],
                  },
                ],
              },
            },
          },
          'llm-deepseek-account': {
            'modelOverrides': {
              'deepseek-reasoner': {
                'name': 'DeepSeek R1',
                'contextWindow': 131072,
              },
            },
          },
        },
        configurableProviders: [
          {
            'provider': 'deepseek-official',
            'displayName': 'DeepSeek 官方',
            'settingsNs': 'llm-deepseek',
          },
          {
            'provider': 'openai',
            'displayName': 'OpenAI',
            'settingsNs': 'llm-pi-ai',
          },
        ],
        runtimeProviders: [
          {'provider': 'deepseek-account', 'displayName': 'DeepSeek 账号'},
        ],
        credentials: {
          'entries': [
            {'ref': 'DEEPSEEK_API_KEY', 'present': true, 'masked': 'sk-***99'},
          ],
        },
        routableProviders: const {'deepseek-official', 'deepseek-account'},
        modelCountsByProvider: const {'openai': 5, 'deepseek-account': 2},
        accountSignedIn: true,
      );

      final ds = profiles.firstWhere((p) => p.id == 'deepseek-official');
      expect(ds.storageKind, ProviderStorageKind.builtinOfficial);
      expect(ds.configured, isTrue);
      expect(ds.maskedCredential, 'sk-***99');

      final openai = profiles.firstWhere((p) => p.id == 'openai');
      expect(openai.displayName, 'OpenAI Enterprise');
      expect(openai.apiProtocol, 'openai-responses');
      expect(openai.perModelOverrides['gpt-5']?.reasoningEnabled, isTrue);
      expect(openai.perModelOverrides['gpt-5']?.supportsImage, isTrue);

      final relay = profiles.firstWhere((p) => p.id == 'my-relay');
      expect(relay.configured, isTrue);
      expect(relay.maskedCredential, '免密钥端点');
      expect(relay.models.single.id, 'qwen-3');
      expect(relay.models.single.reasoningEnabled, isFalse);

      final account = profiles.firstWhere((p) => p.id == 'deepseek-account');
      expect(account.isAccountManaged, isTrue);
      expect(account.configured, isTrue);
      expect(account.perModelOverrides.containsKey('deepseek-reasoner'), isTrue);
    });

    test('enforces llm-pi-ai modelOverrides vs models mutual exclusion and round-trips cleanly', () {
      // Built-in provider without explicit models MUST use modelOverrides (never wipes built-in catalog)
      final builtinPatch = codec.encodeModelMutation(
        providerId: 'openai',
        model: const ProviderModelProfile(
          id: 'gpt-5',
          displayName: 'GPT-5',
          contextWindow: 200000,
          maxTokens: 16384,
          reasoningEnabled: true,
          reasoningEfforts: {'high': 'high', 'off': null, 'low': 'low'},
          supportsImage: true,
        ),
        isBuiltinProvider: true,
        currentNamespaceValue: const {
          'providers': {
            'openai': {'displayName': 'OpenAI'},
          },
        },
      );
      expect(builtinPatch.isValid, isTrue);
      expect(builtinPatch.replaceNamespace, isFalse);
      expect(builtinPatch.usedPerModelOverrides, isTrue);
      expect(builtinPatch.mutationOps.length, 1);
      expect(builtinPatch.mutationOps.single.kind, FormMutationOpKind.set);
      expect(
        builtinPatch.mutationOps.single.path,
        ['providers', 'openai', 'modelOverrides', 'gpt-5'],
      );
      // Backward-compatible merged snapshot remains available for legacy callers.
      expect(builtinPatch.replacementValue, isNotNull);

      final openaiCfg =
          (builtinPatch.replacementValue!['providers'] as Map)['openai'] as Map;
      expect(openaiCfg.containsKey('models'), isFalse);
      final ov = (openaiCfg['modelOverrides'] as Map)['gpt-5'] as Map;
      expect(ov.containsKey('id'), isFalse);
      expect((ov['reasoningEfforts'] as Map).keys.toList(), ['off', 'low', 'high']);
      expect(ov['input'], ['text', 'image']);

      // Custom provider uses explicit `models` list and disables reasoning with literal `false`
      final customPatch = codec.encodeModelMutation(
        providerId: 'my-relay',
        model: const ProviderModelProfile(
          id: 'my-model',
          displayName: 'My Model',
          contextWindow: 64000,
          maxTokens: 4096,
          reasoningEnabled: false,
          supportsImage: false,
        ),
        isBuiltinProvider: false,
        currentNamespaceValue: const {'providers': {}},
      );
      expect(customPatch.isValid, isTrue);
      expect(customPatch.usedPerModelOverrides, isFalse);
      final relayCfg =
          (customPatch.replacementValue!['providers'] as Map)['my-relay'] as Map;
      expect(relayCfg.containsKey('modelOverrides'), isFalse);
      final savedModel = (relayCfg['models'] as List).single as Map;
      expect(savedModel['id'], 'my-model');
      expect(savedModel['reasoningEfforts'], isFalse);
      expect(savedModel['input'], ['text']);

      // Validation rejects maxTokens > contextWindow
      final invalidPatch = codec.encodeModelMutation(
        providerId: 'my-relay',
        model: const ProviderModelProfile(
          id: 'bad-model',
          contextWindow: 4096,
          maxTokens: 8192,
        ),
        isBuiltinProvider: false,
        currentNamespaceValue: const {},
      );
      expect(invalidPatch.isValid, isFalse);
      expect(invalidPatch.validationError, isNotNull);

      // Model removal cleans empty modelOverrides
      final removed = codec.encodeModelRemoval(
        providerId: 'openai',
        modelId: 'gpt-5',
        currentNamespaceValue: builtinPatch.replacementValue!,
      );
      expect(removed.usedPerModelOverrides, isTrue);
      final afterRemove =
          (removed.replacementValue!['providers'] as Map)['openai'] as Map;
      expect(afterRemove.containsKey('modelOverrides'), isFalse);
    });

    test('encodes llm-deepseek provider save and resolves wire protocols accurately', () {
      final dsPatch = codec.encodeProviderSave(
        profile: const ProviderProfile(
          id: 'deepseek-official',
          displayName: 'DeepSeek',
          storageNamespace: 'llm-deepseek',
          baseUrl: 'https://api.deepseek.com/',
          credentialEnvRef: 'DEEPSEEK_API_KEY',
        ),
        currentNamespaceValue: const {},
      );
      expect(dsPatch.isValid, isTrue);
      expect(dsPatch.targetNamespace, 'llm-deepseek');
      expect(dsPatch.replaceNamespace, isFalse);
      expect(dsPatch.mutationOps.length, 2);
      expect(dsPatch.mutationOps.first.value, 'https://api.deepseek.com');

      final badUrl = codec.encodeProviderSave(
        profile: const ProviderProfile(
          id: 'deepseek-official',
          displayName: 'DeepSeek',
          storageNamespace: 'llm-deepseek',
          baseUrl: 'ftp://invalid.host',
        ),
        currentNamespaceValue: const {},
      );
      expect(badUrl.isValid, isFalse);

      expect(
        codec.resolveApiProtocol(explicit: 'llm-pi-ai', providerId: 'anthropic'),
        'anthropic-messages',
      );
      expect(
        codec.resolveApiProtocol(explicit: 'llm-pi-ai', providerId: 'openai'),
        'openai-responses',
      );
      expect(
        codec.resolveApiProtocol(explicit: 'llm-pi-ai', providerId: 'custom'),
        'openai-completions',
      );
      expect(codec.protocolDisplayLabel('llm-deepseek'), 'DeepSeek 官方');
      expect(codec.protocolDisplayLabel('llm-deepseek-account'), 'DeepSeek 账号');
    });
  });

  group('DshAuthPolicy', () {
    const auth = DshAuthPolicy.instance;

    test('detects dsh-auth-* and gbridge-lan-auth-* session cookies accurately', () {
      expect(auth.hasSessionCookie('dsh-auth-session=abc123'), isTrue);
      expect(auth.hasSessionCookie('theme=dark; gbridge-lan-auth-v1=tok999'), isTrue);
      expect(auth.hasSessionCookie('dsh-auth-empty='), isFalse);
      expect(auth.hasSessionCookie('theme=dark; locale=zh-CN'), isFalse);
      expect(auth.hasSessionCookie(''), isFalse);
      expect(auth.sensitiveCookiePatterns, isNotEmpty);
    });

    test('redacts sensitive cookies while preserving safe attributes and builds guidance', () {
      const sample =
          'Set-Cookie: dsh-auth-main=superSecret123; Path=/; SameSite=Lax; gbridge-lan-auth-lan=lanTok456; theme=dark';
      final scrubbed = auth.redactSensitiveCookies(sample);
      expect(scrubbed, isNot(contains('superSecret123')));
      expect(scrubbed, isNot(contains('lanTok456')));
      expect(scrubbed, contains('dsh-auth-main=[REDACTED]'));
      expect(scrubbed, contains('gbridge-lan-auth-lan=[REDACTED]'));
      expect(scrubbed, contains('Path=/'));
      expect(scrubbed, contains('SameSite=Lax'));
      expect(scrubbed, contains('theme=dark'));

      expect(auth.isSensitiveCookieName('dsh-auth-v2'), isTrue);
      expect(auth.isSensitiveCookieName('gbridge-lan-auth-1'), isTrue);
      expect(auth.isSensitiveCookieName('Path'), isFalse);

      final guide = auth.buildAuthGuidance(hostAddress: 'http://192.168.1.9:3080');
      expect(guide.title, isNotEmpty);
      expect(guide.steps.join('\n'), contains('192.168.1.9:3080'));
    });

    test('DiagnosticsRedactor delegates cookie redaction to injected KernelAuthPolicy', () {
      const customPolicy = _CustomCookieAuthPolicy();
      final scrubbed = DiagnosticsRedactor.redactText(
        'Cookie: alt-kernel-auth=top_secret_alt_tok; theme=light',
        authPolicy: customPolicy,
      );
      expect(scrubbed, isNot(contains('top_secret_alt_tok')));
      expect(scrubbed, contains('alt-kernel-auth=[REDACTED_COOKIE]'));
      expect(scrubbed, contains('theme=light'));
    });

    test('WebSessionCookiePolicy delegates default and injected session detection to KernelAuthPolicy', () {
      const standard = WebSessionCookiePolicy.standard;
      expect(standard.hasAuthCookie('dsh-auth-session=abc123'), isTrue);
      expect(standard.hasAuthCookie('gbridge-lan-auth-v1=lanTok456'), isTrue);
      expect(standard.hasAuthCookie('theme=dark'), isFalse);

      const customWebPolicy =
          WebSessionCookiePolicy.fromAuthPolicy(_CustomCookieAuthPolicy());
      expect(customWebPolicy.hasAuthCookie('alt-kernel-auth=tok999'), isTrue);
      expect(customWebPolicy.hasAuthCookie('dsh-auth-session=abc123'), isFalse);
      expect(
        customWebPolicy.shouldPersistCookies(
          cookieHeader: 'alt-kernel-auth=tok999',
          hasSavedCookie: true,
        ),
        isTrue,
      );
      expect(
        customWebPolicy.shouldPersistCookies(
          cookieHeader: 'dsh-auth-session=abc123',
          hasSavedCookie: true,
        ),
        isFalse,
      );
    });

    test('matchPluginNamespaces strips kernel prefix dynamically via injected AgentKernelPort', () {
      const plugin = PluginItem(
        id: '@acme/alt-agent-weather',
        name: 'Weather',
        desc: 'Weather plugin',
        version: '1.0.0',
        enabled: true,
        removable: true,
      );
      const nsList = [
        DshSettingsNamespace(
          ns: 'weather',
          title: '天气配置',
          group: 'plugins',
          subtitle: '',
          schema: {},
          value: {},
        ),
        DshSettingsNamespace(
          ns: 'unrelated',
          title: '无关配置',
          group: 'plugins',
          subtitle: '',
          schema: {},
          value: {},
        ),
      ];
      final matched = matchPluginNamespaces(
        plugin,
        nsList,
        kernel: const _MockAltKernelAdapter(),
      );
      expect(matched.map((e) => e.ns).toList(), ['weather']);
    });
  });

  group('DshSettingsPort, DshBundlePolicy & Phase 2 kernel port contracts', () {
    test('DshSettingsPort maps all SettingsDomain values bidirectionally and classifies namespaces', () {
      const port = DshSettingsPort.instance;
      for (final domain in SettingsDomain.values) {
        final ns = port.namespaceFor(domain);
        expect(ns, isNotEmpty);
        expect(port.domainForNamespace(ns), domain);
      }

      expect(port.namespaceFor(SettingsDomain.defaultModel), 'agent-default-model');
      expect(port.namespaceFor(SettingsDomain.presetRegistry), 'agent-preset-registry');
      expect(port.namespaceFor(SettingsDomain.shellSandbox), 'bash-sandbox');
      expect(port.namespaceFor(SettingsDomain.mcpManager), 'mcp-manager');
      expect(port.namespaceFor(SettingsDomain.sessionTelemetry), 'session-log-deepseek');
      expect(port.namespaceFor(SettingsDomain.multiProviderRegistry), 'llm-pi-ai');

      expect(
        port.dynamicOptionKey(SettingsDomain.presetRegistry, 'selectedDefault'),
        'agent-preset-registry.selectedDefault',
      );
      expect(
        port.dynamicOptionKey(SettingsDomain.permissions, 'defaultPreset'),
        'permission.defaultPreset',
      );

      expect(
        port.conversationSectionNamespaces,
        ['ui-chat', 'ui-conversation', 'ui-theme', 'locale', 'ui-settings-account'],
      );
      expect(
        port.agentRuntimeSectionNamespaces,
        ['subagent', 'subagent-model-selection-settings', 'agent-loop', 'bash-sandbox'],
      );

      expect(port.isModelProviderNamespace('llm-pi-ai'), isTrue);
      expect(port.isModelProviderNamespace('ui-theme'), isFalse);
      expect(port.isWebExtensionNamespace('web-search-deepseek'), isTrue);
      expect(port.isWebExtensionNamespace('web'), isFalse);

      expect(port.requiresLiveDomainHydration('mcp-manager'), isTrue);
      expect(port.requiresLiveDomainHydration('llm-deepseek'), isTrue);
      expect(port.requiresLiveDomainHydration('agent-default-model'), isTrue);
      expect(port.requiresLiveDomainHydration('agent-preset-registry'), isTrue);
      expect(port.requiresLiveDomainHydration('permission'), isTrue);
      expect(port.requiresLiveDomainHydration('ui-theme'), isFalse);

      expect(port.classifyNamespaceCategory('llm-pi-ai'), SettingsNamespaceCategory.model);
      expect(port.classifyNamespaceCategory('bash-sandbox'), SettingsNamespaceCategory.sandbox);
      expect(port.classifyNamespaceCategory('mcp-manager'), SettingsNamespaceCategory.mcp);
      expect(port.classifyNamespaceCategory('ui-theme'), SettingsNamespaceCategory.appearance);
      expect(port.classifyNamespaceCategory('ui-chat'), SettingsNamespaceCategory.chat);
      expect(port.classifyNamespaceCategory('custom-ext'), SettingsNamespaceCategory.general);
      expect(port.formatMcpPluginDisabledHint(), contains('mcp-manager'));
    });

    test('DshBundlePolicy centralizes hidden core bundles, official scope, bridge plugin and restricted built-in chat check', () {
      const policy = DshBundlePolicy.instance;
      expect(policy.hiddenCoreBundles.length, 8);
      expect(policy.isHiddenCoreBundle('@deepseek-ai/dsh-base'), isTrue);
      expect(policy.isHiddenCoreBundle('@deepseek-ai/dsh-web-app'), isTrue);
      expect(policy.isHiddenCoreBundle('third-party-plugin'), isFalse);

      expect(policy.isOfficialBundle('@deepseek-ai/dsh-web-app'), isTrue);
      expect(policy.isOfficialBundle('@deepseek-ai/dsh-mcp'), isTrue);
      expect(policy.isOfficialBundle('@acme/alt-plugin'), isFalse);
      expect(policy.isOfficialBundle('third-party-plugin'), isFalse);

      expect(policy.formatBundleDisplayName('@deepseek-ai/dsh-web-app'), 'dsh-web-app');
      expect(policy.formatBundleDisplayName('third-party-plugin'), 'third-party-plugin');

      expect(policy.isBridgePlugin('dsh-gbridge'), isTrue);
      expect(policy.isBridgePlugin('@grassbag/dsh-gbridge'), isTrue);
      expect(policy.isBridgePlugin('DSH-GBRIDGE'), isTrue);
      expect(policy.isBridgePlugin('alt-bridge'), isFalse);
      expect(policy.isBridgePlugin(''), isFalse);

      expect(
        policy.isRestrictedBuiltInChatPreset(
          kernelVersion: '0.3.0-rc.3',
          presetId: 'chat',
          presetSource: 'builtin',
          bundleName: '@deepseek-ai/dsh-web-app',
          managedByApp: false,
          enabled: true,
          isBroken: false,
        ),
        isTrue,
      );
      expect(
        policy.isRestrictedBuiltInChatPreset(
          kernelVersion: '0.3.0-rc.3',
          presetId: 'standard',
          presetSource: 'builtin',
          bundleName: '@deepseek-ai/dsh-web-app',
          managedByApp: false,
          enabled: true,
          isBroken: false,
        ),
        isFalse,
      );
      expect(
        policy.isRestrictedBuiltInChatPreset(
          kernelVersion: '0.3.0-rc.4',
          presetId: 'chat',
          presetSource: 'builtin',
          bundleName: '@deepseek-ai/dsh-web-app',
          managedByApp: false,
          enabled: true,
          isBroken: false,
        ),
        isFalse,
      );
    });

    test('DshKernelAdapter decodes dynamic runtime modules and approval fallback copy', () {
      const adapter = DshKernelAdapter.instance;
      final modules = adapter.decodeDynamicModules({
        'inventory': [
          {
            'pluginId': 'mod-1',
            'name': 'Live Monitor',
            'description': '实时监控面板',
            'activeRun': {'status': 'running'},
            'agentId': 'agent-a',
          },
          {
            'packages': [
              {
                'id': 'mod-2',
                'name': 'Pkg Helper',
                'latestRun': {'status': 'stopped'},
              },
            ],
          },
        ],
      });
      expect(modules.length, 2);
      expect(modules.first.id, 'mod-1');
      expect(modules.first.status, 'running');
      expect(modules.first.agentId, 'agent-a');
      expect(modules[1].id, 'mod-2');
      expect(modules[1].status, 'stopped');

      final fallbackApproval = adapter.decodeRuntimeModuleApproval(
        interactionId: 'int-11',
        wireKind: 'cordis_run',
        payload: const {},
        defaultModuleName: '动态插件',
        defaultSummary: '请求运行动态插件',
      );
      expect(fallbackApproval, isNotNull);
      expect(fallbackApproval!.moduleName, '动态插件');
      expect(fallbackApproval.summary, '请求运行动态插件');
    });

    test('DshProviderCodec Phase 2 helpers handle inspection, effort mapping, credential updates and removal', () {
      const codec = DshProviderCodec.instance;
      expect(codec.multiProviderNamespace, 'llm-pi-ai');
      expect(codec.builtinOfficialNamespace, 'llm-deepseek');
      expect(codec.builtinAccountNamespace, 'llm-deepseek-account');
      expect(codec.builtinCommandCodeNamespace, 'llm-commandcode');
      expect(codec.isMultiProviderNamespace('llm-pi-ai'), isTrue);
      expect(codec.isBuiltinOfficialNamespace('llm-deepseek'), isTrue);
      expect(codec.isManagedOrReadonlyNamespace('account'), isTrue);
      expect(codec.isManagedOrReadonlyNamespace('plugin-managed'), isTrue);
      expect(codec.isSupportedApiProtocol('openai-responses'), isTrue);
      expect(codec.isSupportedApiProtocol('llm-pi-ai'), isFalse);

      final piAiValue = <String, dynamic>{
        'providers': {
          'relay-a': {
            'apiKeyEnv': 'RELAY_KEY',
            'models': [
              {'id': 'm-1', 'name': 'Model 1', 'reasoningEfforts': {'high': 'high'}},
            ],
          },
          'openai': {
            'apiKeyEnv': 'OPENAI_API_KEY',
            'modelOverrides': {
              'gpt-5': {'name': 'GPT-5 Override', 'reasoningEfforts': {'max': 'ultra'}},
            },
          },
        },
        'customProviders': {
          'relay-b': {'apiKeyEnv': 'RELAY_KEY'},
        },
      };

      expect(codec.extractMultiProviderEntries(piAiValue).keys, containsAll(['relay-a', 'openai']));
      expect(codec.extractStoredModelRaw(piAiValue, 'openai', 'gpt-5')?['name'], 'GPT-5 Override');
      expect(codec.hasStoredModelId(piAiValue, 'relay-a', 'm-1'), isTrue);
      expect(codec.hasStoredModelId(piAiValue, 'relay-a', 'missing'), isFalse);
      expect(
        codec.isEnvRefReferencedInMultiProvider(piAiValue, 'RELAY_KEY', excludeProviderId: 'relay-a'),
        isTrue,
      );
      expect(
        codec.isEnvRefReferencedInMultiProvider(piAiValue, 'OPENAI_API_KEY', excludeProviderId: 'openai'),
        isFalse,
      );

      final connDeepSeek = codec.extractDirectNamespaceConnection(
        'llm-deepseek',
        const {'baseURL': 'https://api.deepseek.com', 'apiKeyEnv': 'DEEPSEEK_API_KEY'},
      );
      expect(connDeepSeek.baseUrl, 'https://api.deepseek.com');
      expect(connDeepSeek.envRef, 'DEEPSEEK_API_KEY');

      final connCmdCode = codec.extractDirectNamespaceConnection(
        'llm-commandcode',
        const {'apiBase': 'https://cc.example', 'apiKeyEnv': 'CC_KEY'},
      );
      expect(connCmdCode.baseUrl, 'https://cc.example');

      final mappedEfforts = codec.reasoningEffortsFromExternalNames(const ['none', 'mid', 'ultra']);
      expect(mappedEfforts.keys.toList(), ['off', 'medium', 'max']);
      expect(mappedEfforts['off'], 'none');
      expect(mappedEfforts['max'], 'ultra');
      expect(codec.serializeReasoningEffortMap({'off': '', 'low': ''}), {'off': null, 'low': 'low'});

      final credPatch = codec.encodeProviderCredentialEndpointUpdate(
        settingsNamespace: 'llm-pi-ai',
        baseUrl: 'https://proxy.example/v1/',
        envRef: 'PROXY_KEY',
        providerId: 'relay-a',
        currentNamespaceValue: piAiValue,
      );
      expect(credPatch.replaceNamespace, isFalse);
      expect(
        credPatch.mutationOps.map((o) => o.path.join('.')).toSet(),
        {'providers.relay-a.baseURL', 'providers.relay-a.apiKeyEnv'},
      );
      expect(
        credPatch.mutationOps.firstWhere((o) => o.path.last == 'baseURL').value,
        'https://proxy.example/v1',
      );
      expect(
        credPatch.mutationOps.firstWhere((o) => o.path.last == 'apiKeyEnv').value,
        'PROXY_KEY',
      );
      expect(
        ((credPatch.replacementValue!['providers'] as Map)['relay-a'] as Map)['baseURL'],
        'https://proxy.example/v1',
      );

      final delPatch = codec.encodeProviderRemoval(
        providerId: 'relay-a',
        currentNamespaceValue: piAiValue,
      );
      expect(delPatch.changed, isTrue);
      expect(delPatch.removedCredentialEnvRef, 'RELAY_KEY');
      expect((delPatch.replacementValue['providers'] as Map).containsKey('relay-a'), isFalse);
      expect(codec.formatDeleteCustomProviderMessage(), contains('llm-pi-ai'));
    });
  });

  group('SchemasteryForm kernel-agnostic IR rendering', () {
    testWidgets('renders directly from FormFieldSpec IR with an alternative AgentKernelPort', (tester) async {
      const ir = FormFieldSpec(
        kind: FormFieldKind.object,
        properties: [
          FormFieldSpec(
            key: 'endpoint',
            kind: FormFieldKind.string,
            title: '服务地址',
            defaultValue: 'https://alt.example',
            hasDefault: true,
          ),
          FormFieldSpec(
            key: 'mode',
            kind: FormFieldKind.string,
            title: '运行模式',
            enumValues: ['fast', 'safe'],
            optionLabels: {'fast': '极速模式', 'safe': '安全模式'},
            defaultValue: 'fast',
            hasDefault: true,
          ),
        ],
      );

      Map<String, dynamic>? submitted;
      await tester.pumpWidget(
        MaterialApp(
          theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
          home: Scaffold(
            body: SingleChildScrollView(
              child: SchemasteryForm(
                kernel: const _MockAltKernelAdapter(),
                fieldSpec: ir,
                initialValues: const {'mode': 'fast'},
                tier: GrassBagGlassTier.solid,
                onSubmit: (values) async {
                  submitted = values;
                  return '模拟保存失败';
                },
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('服务地址'), findsOneWidget);
      expect(find.text('极速模式'), findsOneWidget);
      expect(find.text('安全模式'), findsOneWidget);

      await tester.tap(find.text('安全模式'));
      await tester.pump();
      await tester.tap(find.text('保存配置'));
      await tester.pump();

      expect(submitted?['mode'], 'safe');
      expect(find.text('写入 AltAgent 配置失败（修改已保留）'), findsOneWidget);
      expect(find.text('模拟保存失败'), findsOneWidget);
    });
  });

  group('Phase 4 (R4-A5) turn_process_widget & native_bridge kernel decoupling', () {
    test('NativeRuntimeStatus and GrassBagNativeBridge delegate labels & fallback version to AgentKernelPort', () async {
      // Default DSH descriptor preserves 100% existing behavior
      const defaultStatus = NativeRuntimeStatus();
      expect(defaultStatus.dshVersion, '0.2.2-rc.5');
      expect(defaultStatus.bootstrapCoreLabel, 'DSH');
      expect(
        const NativeRuntimeStatus(dshBootstrapVersion: '0.3.0-rc.2').bootstrapCoreLabel,
        'DSH v0.3.0-rc.2',
      );
      expect(
        defaultStatus == const NativeRuntimeStatus(dshVersion: '0.2.2-rc.5'),
        isTrue,
      );
      expect(
        defaultStatus.hashCode,
        const NativeRuntimeStatus(dshVersion: '0.2.2-rc.5').hashCode,
      );

      // Custom non-DSH kernel produces zero DSH copy or version fallback leakage
      const AgentKernelPort altPort = _MockAltKernelAdapter();
      final altStatus = NativeRuntimeStatus.fromMap(
        const {'dshBootstrapVersion': '2.1.0'},
        kernel: altPort,
      );
      expect(altStatus.dshVersion, '1.4.0-alt');
      expect(altStatus.formatBootstrapCoreLabel(kernel: altPort), 'AltAgent v2.1.0');
      expect(
        const NativeRuntimeStatus().formatBootstrapCoreLabel(kernel: altPort),
        'AltAgent',
      );
      expect(altStatus.copyWith(engineRunning: true).dshVersion, '1.4.0-alt');

      final prevPlatform = debugDefaultTargetPlatformOverride;
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      try {
        final defaultErr = await GrassBagNativeBridge.instance.installMacDshCliCore();
        expect(defaultErr['ok'], isFalse);
        expect(defaultErr['error'], '仅 macOS 客户端支持本机一键安装 DSH 命令行核心');

        final altErr = await GrassBagNativeBridge.instance.installMacDshCliCore(
          kernel: altPort,
        );
        expect(altErr['ok'], isFalse);
        expect(altErr['error'], '仅 macOS 客户端支持本机一键安装 AltAgent 命令行核心');
        expect(altErr['error'].toString().contains('DSH'), isFalse);
      } finally {
        debugDefaultTargetPlatformOverride = prevPlatform;
      }
    });

    testWidgets('TurnView delegates error sign-in action and waiting labels to active AgentKernelPort', (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);

      const errorTurn = NormalizedTurn(
        turnId: 'turn-auth-err',
        status: 'error',
        errorCode: 'account_signed_out',
        errorMessage: 'account_signed_out',
        userMessage: null,
        steps: [],
        assistantText: '',
      );

      Widget buildHarness(NormalizedTurn turn) {
        return UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
            home: Scaffold(
              body: SingleChildScrollView(
                child: TurnView(
                  turn: turn,
                  onOpenTerminal: () {},
                ),
              ),
            ),
          ),
        );
      }

      // Default DSH kernel renders existing DSH sign-in button copy identically
      await tester.pumpWidget(buildHarness(errorTurn));
      await tester.pump();
      expect(find.text('重新登录 DeepSeek'), findsOneWidget);

      // Switching state.kernel to a custom non-DSH kernel updates button label with zero DSH/DeepSeek residual
      ctrl.state = ctrl.state.copyWith(kernel: const _MockAltKernelAdapter());
      await tester.pump();
      expect(find.text('重新登录 AltAgent'), findsOneWidget);
      expect(find.text('重新登录 DeepSeek'), findsNothing);

      // Runtime module approval pause routes through InteractionKind.runtimeModuleApproval
      const streamingTurn = NormalizedTurn(
        turnId: 'turn-runtime-mod',
        status: 'streaming',
        userMessage: null,
        steps: [],
        assistantText: '',
      );
      ctrl.state = ctrl.state.copyWith(
        isStreaming: true,
        activeCordisRequest: const ActiveCordisRunRequest(
          interactionId: 'int-alt-1',
          pluginName: 'alt-mod',
          summary: '运行扩展模块',
          codePreview: '',
        ),
      );
      await tester.pumpWidget(buildHarness(streamingTurn));
      await tester.pump();
      expect(find.text('等待确认动态扩展运行…'), findsOneWidget);
    });
  });

  group('Phase 5 (R5-A6) settings_page kernel decoupling', () {
    setUp(() {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      GrassBagStorage.instance.resetCacheForTest();
      GrassBagController.disableAutoAppUpdateCheck = true;
    });

    tearDown(() {
      GrassBagController.disableAutoAppUpdateCheck = false;
      GrassBagStorage.instance.resetCacheForTest();
    });

    test('KernelRuntimeDescriptor and AgentKernelPortHelpers expose complete settings/host metadata', () {
      const dsh = DshKernelAdapter.instance;
      expect(dsh.corePackageName, '@deepseek-ai/dsh');
      expect(dsh.mcpExtensionId, 'mcp-manager');
      expect(dsh.agentLoopExtensionId, 'agent-loop');
      expect(dsh.webSearchExtensionId, 'web');
      expect(dsh.subagentExtensionId, 'subagent');
      expect(dsh.kernelShortName, 'DSH');
      expect(dsh.accountDisplayName, 'DeepSeek');
      expect(dsh.accountBadgeLabel, 'DS');
      expect(dsh.accountSectionTitle, 'DeepSeek 账号');
      expect(dsh.coreSettingsGroupTitle, 'DSH 核心设置');
      expect(dsh.capabilitiesGroupTitle, 'DSH 能力与扩展');
      expect(dsh.rawSettingsSectionTitle, '全部 DSH 原始配置');
      expect(dsh.desktopAppDisplayName, 'DeepSeek Harness');
      expect(dsh.desktopBundleName, 'DeepSeek Harness.app');
      expect(dsh.desktopCoreLabel, 'DSH Desktop');
      expect(dsh.desktopProfilePathHint, '~/.dsh/profiles/desktop');
      expect(dsh.cliBinaryName, 'dsh');
      expect(dsh.cliWebCommand, 'dsh web');
      expect(dsh.configDirName, '.dsh');
      expect(dsh.containerConfigDirPath, '/root/.dsh');
      expect(dsh.isCoreSettingsManifestGroup('dsh'), isTrue);
      expect(dsh.isCoreSettingsManifestGroup('core'), isTrue);
      expect(dsh.isCoreSettingsManifestGroup('capabilities'), isFalse);
      expect(dsh.formatHostAddressPlaceholder(), 'http://192.168.x.x:3080 或 https://dsh.example.com');
      expect(dsh.formatLocalHostTitle(), '本机 DSH');
      expect(dsh.formatOptionalHelperTitle(), '可选：安装连接助手 (dsh-gbridge)');
      expect(dsh.formatUpgradeBridgePluginToast(), contains('dsh-gbridge'));

      const AgentKernelPort alt = _MockAltKernelAdapter();
      expect(alt.corePackageName, '@acme/alt-agent');
      expect(alt.mcpExtensionId, 'alt-mcp');
      expect(alt.agentLoopExtensionId, 'alt-loop');
      expect(alt.webSearchExtensionId, 'alt-web');
      expect(alt.subagentExtensionId, 'alt-subagent');
      expect(alt.kernelShortName, 'AltAgent');
      expect(alt.accountDisplayName, 'AltAgent');
      expect(alt.accountBadgeLabel, 'AL');
      expect(alt.accountSectionTitle, 'AltAgent 账号');
      expect(alt.coreSettingsGroupTitle, 'AltAgent 核心设置');
      expect(alt.capabilitiesGroupTitle, 'AltAgent 能力与扩展');
      expect(alt.rawSettingsSectionTitle, '全部 AltAgent 原始配置');
      expect(alt.desktopAppDisplayName, 'Alt Agent Runtime');
      expect(alt.desktopBundleName, 'Alt Agent Runtime.app');
      expect(alt.desktopCoreLabel, 'AltAgent Desktop');
      expect(alt.desktopProfilePathHint, '~/.alt-agent/profiles/desktop');
      expect(alt.cliBinaryName, 'alt-agent');
      expect(alt.cliWebCommand, 'alt-agent web');
      expect(alt.configDirName, '.alt-agent');
      expect(alt.containerConfigDirPath, '/root/.alt-agent');
      expect(alt.isCoreSettingsManifestGroup('alt-agent'), isTrue);
      expect(alt.isCoreSettingsManifestGroup('core'), isTrue);
      expect(alt.isCoreSettingsManifestGroup('dsh'), isFalse);
      expect(
        alt.formatHostAddressPlaceholder(),
        'http://192.168.x.x:3080 或 https://alt-agent.example.com',
      );
      expect(alt.formatLocalHostTitle(), '本机 AltAgent');
      expect(alt.formatOptionalHelperTitle(), '可选：安装连接助手 (alt-bridge)');
      expect(alt.formatUpgradeBridgePluginToast(), contains('alt-bridge'));
      expect(alt.formatUpgradeBridgePluginToast(), isNot(contains('dsh')));
    });

    testWidgets('SettingsPage renders default DSH copy and switches cleanly to custom non-DSH kernel with zero DSH leakage', (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(412, 920);
      addTearDown(tester.view.reset);

      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);
      ctrl.setGlassTier(GrassBagGlassTier.solid);
      ctrl.state = ctrl.state.copyWith(
        connectionPhase: ConnectionPhase.connected,
        hosts: [
          ctrl.state.localHost.copyWith(online: true, bridged: true, dshVersion: '1.4.0-alt'),
        ],
        activeHostId: 'local',
        dshNamespaces: const [
          DshSettingsNamespace(
            ns: 'alt-web',
            title: 'Alt Web',
            group: 'capabilities',
            subtitle: '',
            schema: {},
            value: {'searchProvider': 'brave'},
          ),
          DshSettingsNamespace(
            ns: 'alt-subagent',
            title: 'Alt Subagent',
            group: 'capabilities',
            subtitle: '',
            schema: {},
            value: {'maxDepth': 4},
          ),
          DshSettingsNamespace(
            ns: 'alt-loop',
            title: 'Alt Loop',
            group: 'capabilities',
            subtitle: '',
            schema: {},
            value: {'maxParallelToolCalls': 6},
          ),
          DshSettingsNamespace(
            ns: 'alt-mcp',
            title: 'Alt MCP',
            group: 'capabilities',
            subtitle: '',
            schema: {},
            value: {
              'servers': {
                'fs': {'command': 'npx'},
                'git': {'command': 'npx'},
              },
            },
          ),
        ],
      );

      Widget buildSettings({
        SettingsSection? initialSection,
        String? initialHostDetailId,
      }) {
        return UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
            home: SettingsPage(
              key: ValueKey('settings-$initialSection-$initialHostDetailId'),
              initialSection: initialSection,
              initialHostDetailId: initialHostDetailId,
              onOpenWebUi: () {},
            ),
          ),
        );
      }

      // 1. Default DSH kernel preserves existing root settings copy
      await tester.pumpWidget(buildSettings());
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('DeepSeek 账号'), findsOneWidget);
      expect(find.text('DS'), findsOneWidget);
      expect(find.text('DSH 核心设置'), findsOneWidget);
      expect(find.text('DSH 能力与扩展'), findsOneWidget);

      // 2. Switching to custom non-DSH kernel removes all DSH/DeepSeek copy and reads custom extension namespaces
      ctrl.state = ctrl.state.copyWith(
        kernel: const _MockAltKernelAdapter(),
        containerToolkits: const [],
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('AltAgent 账号'), findsOneWidget);
      expect(find.text('AL'), findsOneWidget);
      expect(find.text('AltAgent 核心设置'), findsOneWidget);
      expect(find.text('AltAgent 能力与扩展'), findsOneWidget);
      expect(find.text('brave'), findsOneWidget);
      expect(find.text('深度 4 · 并发 6'), findsOneWidget);
      expect(find.text('2 个服务'), findsOneWidget);
      expect(find.textContaining('DSH'), findsNothing);
      expect(find.textContaining('DeepSeek'), findsNothing);

      // 3. Diagnostics section under custom non-DSH kernel
      await tester.pumpWidget(buildSettings(initialSection: SettingsSection.diagnostics));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('本机 AltAgent'), findsOneWidget);
      expect(find.text('全部 AltAgent 原始配置'), findsOneWidget);
      expect(find.textContaining('DSH'), findsNothing);
      expect(find.textContaining('DeepSeek'), findsNothing);

      // 4. Account section under custom non-DSH kernel
      await tester.pumpWidget(buildSettings(initialSection: SettingsSection.account));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('AltAgent 账号'), findsOneWidget);
      expect(find.text('AL'), findsOneWidget);
      expect(find.text('登录 AltAgent 账号'), findsOneWidget);
      expect(find.textContaining('DSH'), findsNothing);
      expect(find.textContaining('DeepSeek'), findsNothing);

      // 5. Local host detail under custom non-DSH kernel
      await tester.pumpWidget(buildSettings(initialSection: SettingsSection.local));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('AltAgent 引擎版本'), findsOneWidget);
      expect(find.textContaining('DSH'), findsNothing);
      expect(find.textContaining('DeepSeek'), findsNothing);
      expect(find.textContaining('@deepseek-ai/dsh'), findsNothing);
      expect(find.textContaining('~/.dsh/'), findsNothing);

      // 6. Remote host detail under custom non-DSH kernel
      const remoteHost = ManagedHost(
        id: 'alt-remote',
        isLocal: false,
        name: 'AltBox',
        address: 'http://192.168.1.99:3080',
        latency: '5ms',
        online: true,
        bridged: false,
        directMode: true,
        dshVersion: '1.4.0-alt',
      );
      ctrl.state = ctrl.state.copyWith(
        hosts: [ctrl.state.localHost, remoteHost],
        activeHostId: remoteHost.id,
      );
      await tester.pumpWidget(
        buildSettings(
          initialSection: SettingsSection.hosts,
          initialHostDetailId: remoteHost.id,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('直连原版 AltAgent 1.4.0-alt · 无需在远程安装插件'), findsOneWidget);
      expect(find.textContaining('DSH'), findsNothing);
      expect(find.textContaining('dsh web'), findsNothing);
      expect(find.textContaining('dsh-gbridge'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    test('AgentKernelPortHelpers resolves conversationSettingsNamespace & busyEnterMode for DSH and custom kernels (A7)', () {
      const AgentKernelPort dshPort = DshKernelAdapter.instance;
      expect(dshPort.conversationSettingsNamespace, 'ui-conversation');
      expect(dshPort.resolveConversationBusyEnterMode({'busyEnter': 'steer'}), 'steer');
      expect(dshPort.resolveConversationBusyEnterMode({'busyEnter': ' STEER '}), 'steer');
      expect(dshPort.resolveConversationBusyEnterMode({'busyEnter': 'queue'}), 'queue');
      expect(dshPort.resolveConversationBusyEnterMode({'busyEnter': 'unknown'}), 'queue');
      expect(dshPort.resolveConversationBusyEnterMode(const {}), 'queue');
      expect(dshPort.resolveConversationBusyEnterMode(null), 'queue');

      const AgentKernelPort altPort = _MockAltKernelAdapter();
      expect(altPort.conversationSettingsNamespace, 'alt-conversation');
      expect(altPort.resolveConversationBusyEnterMode({'busyEnter': 'steer'}), 'steer');
      expect(altPort.resolveConversationBusyEnterMode({'busyEnter': 'queue'}), 'queue');
    });

    testWidgets('ChatComposerDock send-orb long-press menu reads busyEnter from active kernel conversation namespace (A7)', (tester) async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
      GrassBagStorage.instance.resetCacheForTest();
      GrassBagController.disableAutoAppUpdateCheck = true;

      final container = ProviderContainer();
      final textCtrl = GrassBagComposerTextController(text: '继续补充需求');
      final focusNode = FocusNode();
      addTearDown(() {
        focusNode.dispose();
        textCtrl.dispose();
        container.dispose();
      });

      final ctrl = container.read(appProvider.notifier);
      ctrl.setGlassTier(GrassBagGlassTier.solid);
      ctrl.state = ctrl.state.copyWith(
        kernel: const _MockAltKernelAdapter(),
        connectionPhase: ConnectionPhase.connected,
        isStreaming: true,
        hosts: [
          ctrl.state.localHost.copyWith(online: true, bridged: true, dshVersion: '1.4.0-alt'),
        ],
        activeHostId: 'local',
        // Deliberately populate ONLY the custom kernel's conversation namespace ('alt-conversation'),
        // NOT 'ui-conversation', to prove composer_bar.dart delegates to AgentKernelPort.
        dshNamespaces: const [
          DshSettingsNamespace(
            ns: 'alt-conversation',
            title: 'Alt Conversation',
            group: 'core',
            subtitle: '',
            schema: {},
            value: {'busyEnter': 'steer'},
          ),
        ],
      );

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: child!,
            ),
            home: Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: ChatComposerDock(
                    controller: textCtrl,
                    focusNode: focusNode,
                    onOpenTerminal: () {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Long-press Send orb while streaming with text -> reflects 'steer' from 'alt-conversation'
      await tester.longPress(find.byKey(const ValueKey('composer-action-btn')));
      await tester.pumpAndSettle();
      expect(find.text('生成中发送方式'), findsOneWidget);
      expect(find.text('默认点按改为排队'), findsOneWidget);
      expect(find.text('默认点按改为插话'), findsNothing);

      // Dismiss menu, switch 'alt-conversation' to 'queue', and verify reflection updates
      await tester.tapAt(const Offset(20, 40));
      await tester.pumpAndSettle();
      expect(find.text('生成中发送方式'), findsNothing);

      ctrl.state = ctrl.state.copyWith(
        dshNamespaces: const [
          DshSettingsNamespace(
            ns: 'alt-conversation',
            title: 'Alt Conversation',
            group: 'core',
            subtitle: '',
            schema: {},
            value: {'busyEnter': 'queue'},
          ),
        ],
      );
      await tester.pumpAndSettle();

      await tester.longPress(find.byKey(const ValueKey('composer-action-btn')));
      await tester.pumpAndSettle();
      expect(find.text('生成中发送方式'), findsOneWidget);
      expect(find.text('默认点按改为插话'), findsOneWidget);
      expect(find.text('默认点按改为排队'), findsNothing);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    });
  });

  group('Static architecture decoupling guard (R3-A1 + R3-A2 + R4-A4 + R4-A5 + R5-A6 + A7)', () {
    /// Phase 1 + Phase 2 + Phase 3 (R4-A4) + Phase 4 (R4-A5) + Phase 5 (R5-A6) + Final (A7)
    /// guarded files: kernel-agnostic contracts, core state/models, settings/model UI,
    /// sheets, presets/plugin detail, web auth, inbox, diagnostics, turn_process_widget,
    /// native_bridge, settings_page, and composer_bar.
    ///
    /// Rule 5 allowlist cleared to 0 entries (A7 historic milestone):
    ///   - [x] `lib/ui/chat/composer_bar.dart`
    ///   - [x] `lib/ui/settings/settings_page.dart`
    ///   - [x] `lib/ui/chat/turn_process_widget.dart`
    ///   - [x] `lib/services/native_bridge.dart`
    ///   - [x] `lib/ui/features/presets_manager_page.dart`
    ///   - [x] `lib/ui/features/plugin_detail_page.dart`
    ///   - [x] `lib/ui/common/grassbag_sheets.dart`
    ///   - [x] `lib/ui/web/remote_web_login_page.dart` & `web_ssl_utils.dart`
    ///   - [x] `lib/state/domain_models.dart`
    const guardedFiles = [
      'lib/kernel/agent_kernel_port.dart',
      'lib/kernel/kernel_models.dart',
      'lib/ui/sdui/schemastery_form.dart',
      'lib/state/app_state.dart',
      'lib/state/domain_models.dart',
      'lib/ui/settings/settings_page.dart',
      'lib/ui/settings/model_config_view.dart',
      'lib/ui/settings/dsh_settings_surface.dart',
      'lib/ui/settings/dsh_dynamic_sections.dart',
      'lib/ui/settings/dsh_settings_sheets.dart',
      'lib/ui/common/grassbag_sheets.dart',
      'lib/ui/common/pending_inbox_sheet.dart',
      'lib/ui/chat/composer_bar.dart',
      'lib/ui/chat/turn_process_widget.dart',
      'lib/ui/features/presets_manager_page.dart',
      'lib/ui/features/plugin_detail_page.dart',
      'lib/ui/web/remote_web_login_page.dart',
      'lib/ui/web/web_ssl_utils.dart',
      'lib/services/diagnostics_report.dart',
      'lib/services/native_bridge.dart',
    ];

    const forbiddenProtocolLiterals = [
      '@deepseek-ai/dsh',
      'llm-pi-ai',
      'llm-deepseek',
      'llm-deepseek-account',
      'llm-commandcode',
      'dsh-auth-',
      'gbridge-lan-auth-',
      'cordis_run',
      'mcp-manager',
      'modelOverrides',
      'agent-preset-registry',
      'agent-default-model',
      'bash-sandbox',
      'ui-settings-account',
      'ui-chat',
      'ui-conversation',
      'ui-theme',
      'session-log-deepseek',
      'subagent-model-selection-settings',
      'agent-loop',
      'customProviders',
      'THINKING_LEVELS',
      '~/.dsh/',
    ];

    String resolveAppFile(String relativePath) {
      final direct = File(relativePath);
      if (direct.existsSync()) return direct.readAsStringSync();
      final fromRepoRoot = File('app/$relativePath');
      if (fromRepoRoot.existsSync()) return fromRepoRoot.readAsStringSync();
      fail('Guarded source file not found: $relativePath');
    }

    test('all guarded files contain zero hardcoded DSH/Cordis/Schemastery protocol literals', () {
      for (final relPath in guardedFiles) {
        final content = resolveAppFile(relPath);
        for (final literal in forbiddenProtocolLiterals) {
          expect(
            content.contains(literal),
            isFalse,
            reason:
                '$relPath MUST NOT hardcode private kernel protocol literal "$literal". '
                'Route all kernel-specific protocol rules through lib/kernel/dsh/*.dart.',
          );
        }
      }
    });

    test('kernel contracts and decoupled Phase 2/3/4/5/A7 UI/service/model files never import concrete DSH adapters', () {
      for (final relPath in const [
        'lib/kernel/agent_kernel_port.dart',
        'lib/kernel/kernel_models.dart',
        'lib/state/domain_models.dart',
        'lib/ui/settings/settings_page.dart',
        'lib/ui/settings/model_config_view.dart',
        'lib/ui/settings/dsh_settings_surface.dart',
        'lib/ui/settings/dsh_dynamic_sections.dart',
        'lib/ui/settings/dsh_settings_sheets.dart',
        'lib/ui/common/grassbag_sheets.dart',
        'lib/ui/common/pending_inbox_sheet.dart',
        'lib/ui/chat/composer_bar.dart',
        'lib/ui/chat/turn_process_widget.dart',
        'lib/ui/features/presets_manager_page.dart',
        'lib/ui/features/plugin_detail_page.dart',
        'lib/ui/web/remote_web_login_page.dart',
        'lib/ui/web/web_ssl_utils.dart',
        'lib/services/diagnostics_report.dart',
        'lib/services/native_bridge.dart',
      ]) {
        final content = resolveAppFile(relPath);
        expect(
          content.contains('kernel/dsh/') || content.contains("dsh/"),
          isFalse,
          reason: '$relPath must program strictly against AgentKernelPort and never import kernel/dsh/.',
        );
      }
    });

    test('composer_bar routes conversation preferences through AgentKernelPort with zero ui-conversation literals (A7)', () {
      final composerSrc = resolveAppFile('lib/ui/chat/composer_bar.dart');
      expect(composerSrc.contains('ui-conversation'), isFalse);
      expect(composerSrc.contains('conversationSettingsNamespace'), isTrue);
      expect(composerSrc.contains('resolveConversationBusyEnterMode'), isTrue);
    });

    test('turn_process_widget and native_bridge avoid hardcoded DSH display copy while keeping native channel contracts', () {
      final turnWidgetSrc = resolveAppFile('lib/ui/chat/turn_process_widget.dart');
      expect(turnWidgetSrc.contains('重新登录 DeepSeek'), isFalse);
      expect(turnWidgetSrc.contains("'cordis'"), isFalse);
      expect(turnWidgetSrc.contains('signInActionLabel'), isTrue);
      expect(turnWidgetSrc.contains('formatWaitingInteractionLabel'), isTrue);

      final nativeBridgeSrc = resolveAppFile('lib/services/native_bridge.dart');
      expect(nativeBridgeSrc.contains("'DSH'"), isFalse);
      expect(nativeBridgeSrc.contains("'DSH v"), isFalse);
      expect(nativeBridgeSrc.contains("'0.2.2-rc.5'"), isFalse);
      expect(nativeBridgeSrc.contains('安装 DSH 命令行核心'), isFalse);
      // Native MethodChannel contracts MUST remain intact
      expect(nativeBridgeSrc.contains("'mac.discoverLocalDsh'"), isTrue);
      expect(nativeBridgeSrc.contains("'mac.installCliCore'"), isTrue);
    });

    test('settings_page avoids hardcoded DSH/DeepSeek/bridge display copy and delegates to AgentKernelPort', () {
      final settingsSrc = resolveAppFile('lib/ui/settings/settings_page.dart');
      for (final forbidden in const [
        "'DSH 核心设置'",
        "'DSH 能力与扩展'",
        "'全部 DSH 原始配置'",
        "'本机 DSH'",
        "'DeepSeek 账号'",
        "'DeepSeek Harness.app'",
        'dsh-gbridge',
        'dsh web',
        '/root/.dsh',
        '~/.dsh/',
        '@deepseek-ai/dsh',
        'mcp-manager',
        'agent-loop',
      ]) {
        expect(
          settingsSrc.contains(forbidden),
          isFalse,
          reason: 'settings_page.dart must not hardcode "$forbidden"; route through state.kernel.',
        );
      }
      expect(settingsSrc.contains('kernel.coreSettingsGroupTitle'), isTrue);
      expect(settingsSrc.contains('kernel.capabilitiesGroupTitle'), isTrue);
      expect(settingsSrc.contains('kernel.rawSettingsSectionTitle'), isTrue);
      expect(settingsSrc.contains('kernel.corePackageName'), isTrue);
      expect(settingsSrc.contains('kernel.mcpExtensionId'), isTrue);
      expect(settingsSrc.contains('kernel.agentLoopExtensionId'), isTrue);
      expect(settingsSrc.contains('kernel.desktopProfilePathHint'), isTrue);
    });

    test('plugin_detail_page never hardcodes bridge package identifier directly', () {
      final content = resolveAppFile('lib/ui/features/plugin_detail_page.dart');
      expect(content.contains('dsh-gbridge'), isFalse);
      expect(content.contains('kernel.isBridgePlugin('), isTrue);
    });

    test('schemastery_form never parses raw Schemastery {uid, refs} wire graphs directly', () {
      final content = resolveAppFile('lib/ui/sdui/schemastery_form.dart');
      expect(content.contains("raw['refs']"), isFalse);
      expect(content.contains("containsKey('uid')"), isFalse);
      expect(content.contains('_resolveSchemasteryRef'), isFalse);
    });

    test('non-DSH AgentKernelPort routes official bundle & bridge plugin checks through KernelBundlePolicy (R16-A2)', () {
      const AgentKernelPort altPort = _MockAltKernelAdapter();
      expect(altPort.bundles.isOfficialBundle('@acme/alt-weather'), isTrue);
      expect(altPort.bundles.isOfficialBundle('@deepseek-ai/dsh-weather'), isFalse);
      expect(altPort.bundles.formatBundleDisplayName('@acme/alt-weather'), 'alt-weather');
      expect(
        altPort.bundles.formatBundleDisplayName('@deepseek-ai/dsh-weather'),
        '@deepseek-ai/dsh-weather',
      );
      expect(altPort.bundles.isBridgePlugin('alt-bridge'), isTrue);
      expect(altPort.bundles.isBridgePlugin('@acme/alt-bridge'), isTrue);
      expect(altPort.bundles.isBridgePlugin('dsh-gbridge'), isFalse);
      expect(altPort.bundles.isBridgePlugin('@grassbag/dsh-gbridge'), isFalse);
      expect(altPort.descriptor.bridgePackageName, 'alt-bridge');
    });

    test('all files under app/lib/ui/ have zero direct kernel/dsh/ imports or exports (R16-A2)', () {
      final uiDir = Directory('lib/ui').existsSync()
          ? Directory('lib/ui')
          : Directory('app/lib/ui');
      expect(uiDir.existsSync(), isTrue);

      final dartFiles = uiDir
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'))
          .toList(growable: false);
      expect(dartFiles.length, greaterThan(10));

      final dshDirectiveRe = RegExp(
        r'''^\s*(import|export)\s+['"][^'"]*kernel/dsh/''',
        multiLine: true,
      );
      for (final file in dartFiles) {
        final content = file.readAsStringSync();
        expect(
          dshDirectiveRe.hasMatch(content),
          isFalse,
          reason: '${file.path} MUST NOT directly import or export kernel/dsh/.',
        );
        expect(
          content.contains('kernel/dsh/'),
          isFalse,
          reason: '${file.path} MUST NOT reference kernel/dsh/ directly.',
        );
      }

      final schemasterySrc = resolveAppFile('lib/ui/sdui/schemastery_form.dart');
      expect(schemasterySrc.contains('DshKernelAdapter'), isFalse);
      expect(schemasterySrc.contains('kDefaultAgentKernel'), isTrue);

      final pluginsCenterSrc = resolveAppFile('lib/ui/features/plugins_center_page.dart');
      expect(pluginsCenterSrc.contains('@deepseek-ai/'), isFalse);
      expect(pluginsCenterSrc.contains('dsh-gbridge'), isFalse);
      expect(pluginsCenterSrc.contains('bundles.isOfficialBundle('), isTrue);
      expect(pluginsCenterSrc.contains('bundles.isBridgePlugin('), isTrue);

      final appStateSrc = resolveAppFile('lib/state/app_state.dart');
      final nonCommentAppStateLines = appStateSrc
          .split('\n')
          .where((line) => !line.trimLeft().startsWith('//'))
          .join('\n');
      expect(nonCommentAppStateLines.contains('@deepseek-ai/'), isFalse);
      expect(nonCommentAppStateLines.contains('dsh-gbridge'), isFalse);
    });

    test('app_state Mini-App check & RPC channel narrow segments contain zero hardcoded DSH literals', () {
      final appStateSrc = resolveAppFile('lib/state/app_state.dart');

      final checkStart = appStateSrc.indexOf('Future<MiniAppToolAccess> checkMiniAppTools(');
      final checkEnd = appStateSrc.indexOf('Future<bool> syncMiniAppCatalogNow(', checkStart);
      expect(checkStart, greaterThan(0));
      expect(checkEnd, greaterThan(checkStart));
      final checkSegment = appStateSrc.substring(checkStart, checkEnd);
      expect(checkSegment.contains('DSH'), isFalse);
      expect(checkSegment.contains('miniAppRpcTools'), isTrue);
      expect(checkSegment.contains('formatOfflineDraftFallbackMessage'), isTrue);
      expect(checkSegment.contains('formatToolsUnavailableMessage'), isTrue);

      final rpcStart = appStateSrc.indexOf("if (type == 'miniapp.rpc') {");
      final rpcEnd = appStateSrc.indexOf("} else if (type == 'session.error') {", rpcStart);
      expect(rpcStart, greaterThan(0));
      expect(rpcEnd, greaterThan(rpcStart));
      final rpcSegment = appStateSrc.substring(rpcStart, rpcEnd);
      expect(rpcSegment.contains('DSH'), isFalse);
      expect(rpcSegment.contains('isCompatibleRpcProtocol'), isTrue);
      expect(rpcSegment.contains("data['protocol'] == 2"), isFalse);

      expect(appStateSrc.contains("client.stream.subscribe('miniapp:v2')"), isFalse);
      expect(appStateSrc.contains('preferredRpcProtocols'), isTrue);
    });
  });

  group('Mini-App kernel capabilities & MiniAppKernelBridgePolicy (M1-C)', () {
    test('KernelCapabilities exposes all 4 Mini-App flags across default, minimal, full, copyWith, toMap and equality', () {
      const defaults = KernelCapabilities();
      expect(defaults.miniAppRpcTools, isFalse);
      expect(defaults.miniAppHotPreview, isFalse);
      expect(defaults.miniAppOfflineValidator, isFalse);
      expect(defaults.miniAppSkillAutoSeed, isFalse);

      const minimal = KernelCapabilities.minimal();
      expect(minimal.miniAppRpcTools, isFalse);
      expect(minimal.miniAppHotPreview, isFalse);
      expect(minimal.miniAppOfflineValidator, isFalse);
      expect(minimal.miniAppSkillAutoSeed, isFalse);

      const full = KernelCapabilities.full();
      expect(full.miniAppRpcTools, isTrue);
      expect(full.miniAppHotPreview, isTrue);
      expect(full.miniAppOfflineValidator, isTrue);
      expect(full.miniAppSkillAutoSeed, isTrue);

      const adapter = DshKernelAdapter();
      expect(adapter.capabilities.miniAppRpcTools, isTrue);
      expect(adapter.capabilities.miniAppHotPreview, isTrue);
      expect(adapter.capabilities.miniAppOfflineValidator, isTrue);
      expect(adapter.capabilities.miniAppSkillAutoSeed, isTrue);
      expect(adapter.capabilities, equals(kDshRuntimeCapabilities));
      expect(full.memoryManagement, isTrue);
      expect(full.skillsManagement, isTrue);
      expect(full.messagingGateway, isTrue);
      expect(full.groupChats, isTrue);
      expect(kDshRuntimeCapabilities.memoryManagement, isFalse);
      expect(kDshRuntimeCapabilities.skillsManagement, isFalse);
      expect(kDshRuntimeCapabilities.messagingGateway, isFalse);
      expect(kDshRuntimeCapabilities.groupChats, isFalse);

      final map = full.toMap();
      expect(map['miniAppRpcTools'], isTrue);
      expect(map['miniAppHotPreview'], isTrue);
      expect(map['miniAppOfflineValidator'], isTrue);
      expect(map['miniAppSkillAutoSeed'], isTrue);

      final patched = minimal.copyWith(
        miniAppRpcTools: true,
        miniAppHotPreview: true,
        miniAppOfflineValidator: true,
        miniAppSkillAutoSeed: true,
      );
      expect(patched.miniAppRpcTools, isTrue);
      expect(patched.miniAppHotPreview, isTrue);
      expect(patched.miniAppOfflineValidator, isTrue);
      expect(patched.miniAppSkillAutoSeed, isTrue);
      expect(patched, isNot(equals(minimal)));
      expect(
        patched,
        equals(
          minimal.copyWith(
            miniAppRpcTools: true,
            miniAppHotPreview: true,
            miniAppOfflineValidator: true,
            miniAppSkillAutoSeed: true,
          ),
        ),
      );
      expect(
        patched.hashCode,
        equals(
          minimal.copyWith(
            miniAppRpcTools: true,
            miniAppHotPreview: true,
            miniAppOfflineValidator: true,
            miniAppSkillAutoSeed: true,
          ).hashCode,
        ),
      );
    });

    test('DshMiniAppBridgePolicy prioritizes miniapp:v3 over miniapp:v2 and degrades safely', () {
      const AgentKernelPort dshPort = DshKernelAdapter.instance;
      final policy = dshPort.miniAppBridgePolicy;
      expect(policy, isA<DshMiniAppBridgePolicy>());
      expect(policy.preferredRpcProtocols, ['miniapp:v3', 'miniapp:v2']);
      expect(policy.primaryRpcProtocol, 'miniapp:v3');

      expect(policy.supportsProtocol('miniapp:v3'), isTrue);
      expect(policy.supportsProtocol('miniapp:v2'), isTrue);
      expect(policy.supportsProtocol('miniapp:v1'), isFalse);
      expect(policy.supportsProtocol(''), isFalse);

      expect(policy.isCompatibleRpcProtocol(3), isTrue);
      expect(policy.isCompatibleRpcProtocol(2), isTrue);
      expect(policy.isCompatibleRpcProtocol('miniapp:v3'), isTrue);
      expect(policy.isCompatibleRpcProtocol('miniapp:v2'), isTrue);
      expect(policy.isCompatibleRpcProtocol('3'), isTrue);
      expect(policy.isCompatibleRpcProtocol('2'), isTrue);
      expect(policy.isCompatibleRpcProtocol(1), isFalse);
      expect(policy.isCompatibleRpcProtocol(null), isFalse);

      expect(
        policy.selectBestProtocol(const ['miniapp:v2', 'miniapp:v3']),
        'miniapp:v3',
      );
      expect(
        policy.selectBestProtocol(const ['miniapp:v2']),
        'miniapp:v2',
      );
      expect(
        policy.selectBestProtocol(const ['miniapp:v1']),
        'miniapp:v2',
      );
      expect(
        policy.selectBestProtocol(const []),
        'miniapp:v2',
      );

      expect(policy.shouldNegotiateHotPreview(const KernelCapabilities.full()), isTrue);
      expect(policy.shouldNegotiateHotPreview(const KernelCapabilities.minimal()), isFalse);
      expect(
        policy.shouldNegotiateHotPreview(
          const KernelCapabilities(miniAppRpcTools: true, miniAppHotPreview: false),
        ),
        isFalse,
      );
      expect(
        policy.shouldNegotiateHotPreview(
          const KernelCapabilities(miniAppRpcTools: false, miniAppHotPreview: true),
        ),
        isFalse,
      );
    });

    test('GenericMiniAppKernelBridgePolicy formats CustomCore messages with zero DSH leakage', () {
      const customDescriptor = KernelRuntimeDescriptor(
        kernelId: 'custom-core',
        displayName: 'CustomCore Runtime',
        shortName: 'CustomCore',
        configPathHint: '~/.custom-core/config.json',
        installGuide: 'custom-core init',
      );

      const generic = GenericMiniAppKernelBridgePolicy.instance;
      expect(generic.preferredRpcProtocols, ['miniapp:v2']);
      expect(generic.primaryRpcProtocol, 'miniapp:v2');
      expect(generic.supportsProtocol('miniapp:v2'), isTrue);
      expect(generic.supportsProtocol('miniapp:v3'), isFalse);
      expect(generic.selectBestProtocol(const ['miniapp:v3', 'miniapp:v2']), 'miniapp:v2');
      expect(generic.selectBestProtocol(const ['miniapp:v3']), 'miniapp:v2');

      final unavailableDefault = generic.formatToolsUnavailableMessage(customDescriptor);
      expect(unavailableDefault, contains('CustomCore'));
      expect(unavailableDefault.contains('DSH'), isFalse);

      final unavailableWithDetail = generic.formatToolsUnavailableMessage(
        customDescriptor,
        detail: '直连模式只能生成草稿。',
      );
      expect(unavailableWithDetail, contains('CustomCore'));
      expect(unavailableWithDetail, contains('直连模式只能生成草稿'));
      expect(unavailableWithDetail.contains('DSH'), isFalse);

      final offlineFallback = generic.formatOfflineDraftFallbackMessage(customDescriptor);
      expect(offlineFallback, contains('CustomCore'));
      expect(offlineFallback.contains('DSH'), isFalse);

      // Even DshMiniAppBridgePolicy derives brand text dynamically from descriptor.effectiveShortName.
      final dshPolicyCustomMsg =
          DshMiniAppBridgePolicy.instance.formatToolsUnavailableMessage(customDescriptor);
      expect(dshPolicyCustomMsg, contains('CustomCore'));
      expect(dshPolicyCustomMsg.contains('DSH'), isFalse);

      // Non-DSH AgentKernelPort without explicit policy falls back to GenericMiniAppKernelBridgePolicy.
      const AgentKernelPort altPort = _MockAltKernelAdapter();
      expect(altPort.miniAppBridgePolicy, isA<GenericMiniAppKernelBridgePolicy>());
    });

    test('GrassBagController.checkMiniAppTools degrades gracefully when miniAppRpcTools is false', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
      GrassBagStorage.instance.resetCacheForTest();
      GrassBagController.disableAutoAppUpdateCheck = true;

      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);

      const altKernel = _MockAltKernelAdapter();
      expect(altKernel.capabilities.miniAppRpcTools, isFalse);
      ctrl.state = ctrl.state.copyWith(kernel: altKernel);

      final access = await ctrl.checkMiniAppTools();
      expect(access.canBuild, isFalse);
      expect(access.canInvoke, isFalse);
      expect(access.message, contains('AltAgent'));
      expect(access.message.contains('DSH'), isFalse);
      expect(
        access.message,
        altKernel.miniAppBridgePolicy
            .formatOfflineDraftFallbackMessage(altKernel.descriptor),
      );
    });
  });
}

class _MockAltBundlePolicy implements KernelBundlePolicy {
  const _MockAltBundlePolicy();

  static const String _officialScopePrefix = '@acme/';
  static const String _bridgePluginId = 'alt-bridge';

  @override
  Set<String> get hiddenCoreBundles => const {'@acme/alt-core'};

  @override
  bool isHiddenCoreBundle(String bundleId) =>
      hiddenCoreBundles.contains(bundleId);

  @override
  bool isOfficialBundle(String bundleId) =>
      bundleId.trim().startsWith(_officialScopePrefix);

  @override
  String formatBundleDisplayName(String bundleId) =>
      bundleId.startsWith(_officialScopePrefix)
          ? bundleId.substring(_officialScopePrefix.length)
          : bundleId;

  @override
  bool isBridgePlugin(String pluginId) {
    final id = pluginId.trim().toLowerCase();
    if (id.isEmpty) return false;
    return id == _bridgePluginId || id.endsWith('/$_bridgePluginId');
  }

  @override
  bool isRestrictedBuiltInChatPreset({
    required String kernelVersion,
    required String presetId,
    required String presetSource,
    required String? bundleName,
    required bool managedByApp,
    required bool enabled,
    required bool isBroken,
  }) =>
      false;
}

class _CustomCookieAuthPolicy implements KernelAuthPolicy {
  const _CustomCookieAuthPolicy();

  @override
  List<RegExp> get sensitiveCookiePatterns => [
        RegExp(r'\b(alt-kernel-auth)=([^;\s]+)'),
      ];

  @override
  List<String> get sessionCookiePrefixes => const ['alt-kernel-auth'];

  @override
  bool hasSessionCookie(String cookies) => cookies.contains('alt-kernel-auth=');

  @override
  bool isSensitiveCookieName(String cookieName) =>
      cookieName.toLowerCase().startsWith('alt-kernel-auth');

  @override
  String redactSensitiveCookies(
    String input, {
    String replacement = '[REDACTED]',
  }) =>
      input.replaceAllMapped(
        RegExp(r'\b(alt-kernel-auth)=([^;\s]+)'),
        (m) => '${m.group(1)}=$replacement',
      );

  @override
  KernelAuthGuidance buildAuthGuidance({String? hostAddress}) =>
      const KernelAuthGuidance(title: 'Alt Login', summary: 'Sign in');
}

class _MockAltSettingsPort implements KernelSettingsPort {
  const _MockAltSettingsPort();

  @override
  String namespaceFor(SettingsDomain domain) => switch (domain) {
        SettingsDomain.conversation => 'alt-conversation',
        SettingsDomain.webSearch => 'alt-web',
        SettingsDomain.subagent => 'alt-subagent',
        SettingsDomain.agentLoop => 'alt-loop',
        SettingsDomain.mcpManager => 'alt-mcp',
        _ => DshSettingsPort.instance.namespaceFor(domain),
      };

  @override
  SettingsDomain? domainForNamespace(String namespaceId) => switch (namespaceId.trim()) {
        'alt-conversation' => SettingsDomain.conversation,
        'alt-web' => SettingsDomain.webSearch,
        'alt-subagent' => SettingsDomain.subagent,
        'alt-loop' => SettingsDomain.agentLoop,
        'alt-mcp' => SettingsDomain.mcpManager,
        _ => DshSettingsPort.instance.domainForNamespace(namespaceId),
      };

  @override
  String dynamicOptionKey(SettingsDomain domain, String fieldKey) =>
      '${namespaceFor(domain)}.$fieldKey';

  @override
  List<String> get conversationSectionNamespaces =>
      DshSettingsPort.instance.conversationSectionNamespaces;

  @override
  List<String> get agentRuntimeSectionNamespaces =>
      const ['alt-subagent', 'alt-loop'];

  @override
  bool isModelProviderNamespace(String namespaceId) =>
      DshSettingsPort.instance.isModelProviderNamespace(namespaceId);

  @override
  bool isWebExtensionNamespace(String namespaceId) =>
      namespaceId.startsWith('alt-web-');

  @override
  bool requiresLiveDomainHydration(String namespaceId) =>
      namespaceId == 'alt-mcp' ||
      DshSettingsPort.instance.requiresLiveDomainHydration(namespaceId);

  @override
  SettingsNamespaceCategory classifyNamespaceCategory(String namespaceId) =>
      DshSettingsPort.instance.classifyNamespaceCategory(namespaceId);

  @override
  String formatMcpPluginDisabledHint() =>
      '在插件中心启用 alt-mcp 后即可添加 MCP 服务。';
}
