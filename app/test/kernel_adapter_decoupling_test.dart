import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/kernel/agent_kernel_port.dart';
import 'package:grassbag/kernel/dsh/dsh_auth_policy.dart';
import 'package:grassbag/kernel/dsh/dsh_catalog.dart' as kernel_catalog;
import 'package:grassbag/kernel/dsh/dsh_kernel_adapter.dart';
import 'package:grassbag/kernel/dsh/dsh_provider_codec.dart';
import 'package:grassbag/kernel/dsh/dsh_runtime_descriptor.dart';
import 'package:grassbag/kernel/dsh/dsh_schema_normalizer.dart';
import 'package:grassbag/kernel/kernel_models.dart';
import 'package:grassbag/state/dsh_catalog.dart' as compat_catalog;
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/sdui/schemastery_form.dart';

/// Minimal non-DSH mock kernel used to verify that UI components like
/// [SchemasteryForm] operate purely on [AgentKernelPort] & [FormFieldSpec] IR.
class _MockAltKernelAdapter implements AgentKernelPort {
  const _MockAltKernelAdapter();

  @override
  KernelRuntimeDescriptor get descriptor => const KernelRuntimeDescriptor(
        kernelId: 'alt-agent',
        displayName: 'Alt Agent Runtime',
        shortName: 'AltAgent',
        configPathHint: '~/.alt-agent/config.toml',
        installGuide: 'brew install alt-agent',
      );

  @override
  KernelCapabilities get capabilities => const KernelCapabilities.minimal();

  @override
  KernelAuthPolicy get authPolicy => DshAuthPolicy.instance;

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
  }) =>
      null;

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
      expect(adapter.descriptor.configPathHint, isNotEmpty);
      expect(adapter.descriptor.installGuide, isNotEmpty);
      expect(adapter.capabilities, equals(const KernelCapabilities.full()));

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
      expect(builtinPatch.replaceNamespace, isTrue);
      expect(builtinPatch.usedPerModelOverrides, isTrue);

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

  group('Static architecture decoupling guard (R3-A1)', () {
    /// Phase 1 guarded files: kernel-agnostic contracts and decoupled form UI.
    ///
    /// Phase 2 (R3-A2) & R3-B4 planned expansion checklist (DO NOT add until
    /// their respective migration PRs land):
    ///   - [ ] `lib/ui/sdui/schema_surface.dart` (replace `kDshFieldCatalog` / `kDshOptionLabels` with IR)
    ///   - [ ] `lib/services/diagnostics_report.dart` (delegate cookie patterns to `KernelAuthPolicy` in R3-B4)
    ///   - [ ] `lib/ui/web/official_web_page.dart` & `remote_web_login_page.dart` (use `KernelAuthPolicy.hasSessionCookie`)
    ///   - [ ] `lib/ui/settings/model_config_view.dart` (delegate to `ProviderCodecPort` in R3-A2)
    ///   - [ ] `lib/ui/settings/dsh_dynamic_sections.dart` (consume `AgentKernelPort` in R3-A2)
    ///   - [ ] `lib/state/app_state.dart` (replace `cordis_run`, `llm-pi-ai`, `llm-deepseek` via `AgentKernelPort` in R3-A2)
    const guardedFiles = [
      'lib/kernel/agent_kernel_port.dart',
      'lib/kernel/kernel_models.dart',
      'lib/ui/sdui/schemastery_form.dart',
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
    ];

    String resolveAppFile(String relativePath) {
      final direct = File(relativePath);
      if (direct.existsSync()) return direct.readAsStringSync();
      final fromRepoRoot = File('app/$relativePath');
      if (fromRepoRoot.existsSync()) return fromRepoRoot.readAsStringSync();
      fail('Guarded source file not found: $relativePath');
    }

    test('kernel contracts and schemastery_form contain zero hardcoded DSH/Cordis/Schemastery protocol literals', () {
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

    test('kernel port contracts never import concrete DSH adapters', () {
      for (final relPath in const [
        'lib/kernel/agent_kernel_port.dart',
        'lib/kernel/kernel_models.dart',
      ]) {
        final content = resolveAppFile(relPath);
        expect(
          content.contains('dsh/'),
          isFalse,
          reason: '$relPath must remain 100% kernel-agnostic and never import dsh/.',
        );
      }
    });

    test('schemastery_form never parses raw Schemastery {uid, refs} wire graphs directly', () {
      final content = resolveAppFile('lib/ui/sdui/schemastery_form.dart');
      expect(content.contains("raw['refs']"), isFalse);
      expect(content.contains("containsKey('uid')"), isFalse);
      expect(content.contains('_resolveSchemasteryRef'), isFalse);
    });
  });
}
