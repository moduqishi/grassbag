import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/kernel/agent_kernel_port.dart';
import 'package:grassbag/kernel/dsh/dsh_auth_policy.dart';
import 'package:grassbag/kernel/dsh/dsh_bundle_policy.dart';
import 'package:grassbag/kernel/dsh/dsh_provider_codec.dart';
import 'package:grassbag/kernel/dsh/dsh_schema_normalizer.dart';
import 'package:grassbag/kernel/dsh/dsh_settings_port.dart';
import 'package:grassbag/kernel/kernel_models.dart';
import 'package:grassbag/services/app_update_transport.dart';
import 'package:grassbag/services/dsh_registry_update.dart';

/// Simulates server-side DSH `settings/mutate` applying path-addressed
/// [FormMutationOp]s onto the latest stored namespace object.
Map<String, dynamic> applyMutationOps(
  Map<String, dynamic> serverRoot,
  List<FormMutationOp> ops,
) {
  final root = _deepCopyMap(serverRoot);
  for (final op in ops) {
    if (op.path.isEmpty) continue;
    if (op.kind == FormMutationOpKind.set) {
      var cursor = root;
      for (var i = 0; i < op.path.length - 1; i++) {
        final seg = op.path[i];
        final existing = cursor[seg];
        if (existing is Map<String, dynamic>) {
          cursor = existing;
        } else if (existing is Map) {
          final next = _deepCopyMap(Map<String, dynamic>.from(existing));
          cursor[seg] = next;
          cursor = next;
        } else {
          final created = <String, dynamic>{};
          cursor[seg] = created;
          cursor = created;
        }
      }
      cursor[op.path.last] = _deepCopy(op.value);
    } else {
      var cursor = root;
      var found = true;
      for (var i = 0; i < op.path.length - 1; i++) {
        final seg = op.path[i];
        final next = cursor[seg];
        if (next is Map<String, dynamic>) {
          cursor = next;
        } else {
          found = false;
          break;
        }
      }
      if (found) {
        cursor.remove(op.path.last);
      }
    }
  }
  return root;
}

Map<String, dynamic> _deepCopyMap(Map<String, dynamic> src) =>
    Map<String, dynamic>.from(_deepCopy(src) as Map);

dynamic _deepCopy(dynamic src) {
  if (src is Map) {
    return <String, dynamic>{
      for (final e in src.entries) e.key.toString(): _deepCopy(e.value),
    };
  }
  if (src is List) {
    return [for (final item in src) _deepCopy(item)];
  }
  return src;
}

AppUpdateHttpResponse _jsonResponse(Object payload) =>
    AppUpdateHttpResponse(statusCode: 200, body: jsonEncode(payload));

class _CustomAltKernelPort implements AgentKernelPort {
  const _CustomAltKernelPort(this.descriptor);

  @override
  final KernelRuntimeDescriptor descriptor;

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
      submitLabel;

  @override
  String formatSaveErrorTitle() => '保存失败';

  @override
  String formatDeleteEntryMessage() => '确认删除';
}

void main() {
  group('DshProviderCodec field-level diff patches (concurrent multi-device safety)', () {
    const codec = DshProviderCodec.instance;

    test('editing Provider A baseURL on phone never overwrites concurrently added Provider B on desktop', () {
      // Stale snapshot on phone (before desktop added provider-b)
      final phoneSnapshot = <String, dynamic>{
        'providers': {
          'provider-a': {
            'displayName': 'Provider A',
            'api': 'openai-completions',
            'baseURL': 'https://old-a.example/v1',
            'apiKeyEnv': 'PROVIDER_A_API_KEY',
            'models': [
              {'id': 'a-chat', 'name': 'A Chat', 'reasoningEfforts': false, 'input': ['text']},
            ],
          },
        },
      };

      // Latest authoritative state on desktop (provider-b was concurrently added)
      final desktopServerState = <String, dynamic>{
        'providers': {
          'provider-a': {
            'displayName': 'Provider A',
            'api': 'openai-completions',
            'baseURL': 'https://old-a.example/v1',
            'apiKeyEnv': 'PROVIDER_A_API_KEY',
            'models': [
              {'id': 'a-chat', 'name': 'A Chat', 'reasoningEfforts': false, 'input': ['text']},
            ],
          },
          'provider-b': {
            'displayName': 'Desktop New Provider B',
            'api': 'anthropic-messages',
            'baseURL': 'https://desktop-b.example/v1',
            'apiKeyEnv': 'PROVIDER_B_API_KEY',
          },
        },
      };

      final patch = codec.encodeProviderSave(
        profile: const ProviderProfile(
          id: 'provider-a',
          displayName: 'Provider A',
          storageNamespace: 'llm-pi-ai',
          apiProtocol: 'openai-completions',
          baseUrl: 'https://new-a.example/v1/',
          credentialEnvRef: 'PROVIDER_A_API_KEY',
        ),
        currentNamespaceValue: phoneSnapshot,
      );

      expect(patch.isValid, isTrue);
      expect(patch.targetNamespace, 'llm-pi-ai');
      expect(patch.replaceNamespace, isFalse);
      expect(patch.mutationOps.length, 1);
      expect(patch.mutationOps.single.kind, FormMutationOpKind.set);
      expect(patch.mutationOps.single.path, ['providers', 'provider-a', 'baseURL']);
      expect(patch.mutationOps.single.value, 'https://new-a.example/v1');

      // Apply phone's diff ops onto desktop's latest state
      final merged = applyMutationOps(desktopServerState, patch.mutationOps);
      final providers = merged['providers'] as Map<String, dynamic>;
      expect((providers['provider-a'] as Map)['baseURL'], 'https://new-a.example/v1');
      expect((providers['provider-a'] as Map)['apiKeyEnv'], 'PROVIDER_A_API_KEY');
      expect((providers['provider-a'] as Map)['models'], hasLength(1));
      // Desktop's Provider B is 100% preserved!
      expect(providers.containsKey('provider-b'), isTrue);
      expect((providers['provider-b'] as Map)['baseURL'], 'https://desktop-b.example/v1');
    });

    test('clearing Provider A baseURL emits minimal unset op and supports previousRaw & forceReplace fallback', () {
      final phoneSnapshot = <String, dynamic>{
        'providers': {
          'provider-a': {
            'displayName': 'Provider A',
            'api': 'openai-completions',
            'baseURL': 'https://old-a.example/v1',
            'apiKeyEnv': 'PROVIDER_A_API_KEY',
          },
        },
      };

      final unsetPatch = codec.encodeProviderSave(
        profile: const ProviderProfile(
          id: 'provider-a',
          displayName: 'Provider A',
          storageNamespace: 'llm-pi-ai',
          apiProtocol: 'openai-completions',
          baseUrl: '',
          credentialEnvRef: 'PROVIDER_A_API_KEY',
        ),
        currentNamespaceValue: phoneSnapshot,
      );
      expect(unsetPatch.replaceNamespace, isFalse);
      expect(unsetPatch.mutationOps.length, 1);
      expect(unsetPatch.mutationOps.single.kind, FormMutationOpKind.unset);
      expect(unsetPatch.mutationOps.single.path, ['providers', 'provider-a', 'baseURL']);

      // Using explicit previousRaw with empty currentNamespaceValue still produces minimal diff
      final diffWithPreviousRaw = codec.encodeProviderSave(
        profile: const ProviderProfile(
          id: 'provider-a',
          displayName: 'Provider A',
          storageNamespace: 'llm-pi-ai',
          apiProtocol: 'openai-completions',
          baseUrl: 'https://updated.example/v1',
          credentialEnvRef: 'PROVIDER_A_API_KEY',
        ),
        currentNamespaceValue: const {},
        previousRaw: const {
          'displayName': 'Provider A',
          'api': 'openai-completions',
          'baseURL': 'https://old-a.example/v1',
          'apiKeyEnv': 'PROVIDER_A_API_KEY',
        },
      );
      expect(diffWithPreviousRaw.replaceNamespace, isFalse);
      expect(diffWithPreviousRaw.mutationOps.length, 1);
      expect(diffWithPreviousRaw.mutationOps.single.path, ['providers', 'provider-a', 'baseURL']);

      // Explicit forceReplaceNamespace safely falls back to whole-namespace replace
      final forced = codec.encodeProviderSave(
        profile: const ProviderProfile(
          id: 'provider-a',
          displayName: 'Provider A',
          storageNamespace: 'llm-pi-ai',
          apiProtocol: 'openai-completions',
          baseUrl: 'https://updated.example/v1',
        ),
        currentNamespaceValue: phoneSnapshot,
        forceReplaceNamespace: true,
      );
      expect(forced.replaceNamespace, isTrue);
      expect(forced.mutationOps, isEmpty);
      expect(forced.replacementValue, isNotNull);
    });

    test('encodeModelMutation on built-in modelOverrides diffs individual fields and preserves sibling overrides & providers', () {
      final phoneSnapshot = <String, dynamic>{
        'providers': {
          'openai': {
            'displayName': 'OpenAI',
            'modelOverrides': {
              'gpt-5': {
                'name': 'GPT-5',
                'contextWindow': 200000,
                'maxTokens': 8192,
                'reasoningEfforts': {'off': null, 'low': 'low', 'medium': 'medium', 'high': 'high'},
                'input': ['text', 'image'],
              },
            },
          },
        },
      };

      final desktopServerState = <String, dynamic>{
        'providers': {
          'openai': {
            'displayName': 'OpenAI',
            'modelOverrides': {
              'gpt-5': {
                'name': 'GPT-5',
                'contextWindow': 200000,
                'maxTokens': 8192,
                'reasoningEfforts': {'off': null, 'low': 'low', 'medium': 'medium', 'high': 'high'},
                'input': ['text', 'image'],
              },
              'gpt-4o': {
                'name': 'GPT-4o Custom',
                'maxTokens': 4096,
              },
            },
          },
          'provider-b': {
            'displayName': 'Provider B',
            'baseURL': 'https://b.example/v1',
          },
        },
      };

      final patch = codec.encodeModelMutation(
        providerId: 'openai',
        model: const ProviderModelProfile(
          id: 'gpt-5',
          displayName: 'GPT-5',
          contextWindow: 200000,
          maxTokens: 16384,
          reasoningEnabled: true,
          reasoningEfforts: {'off': null, 'low': 'low', 'medium': 'medium', 'high': 'high'},
          supportsImage: true,
        ),
        isBuiltinProvider: true,
        currentNamespaceValue: phoneSnapshot,
      );

      expect(patch.isValid, isTrue);
      expect(patch.replaceNamespace, isFalse);
      expect(patch.usedPerModelOverrides, isTrue);
      expect(patch.mutationOps.length, 1);
      expect(patch.mutationOps.single.kind, FormMutationOpKind.set);
      expect(
        patch.mutationOps.single.path,
        ['providers', 'openai', 'modelOverrides', 'gpt-5', 'maxTokens'],
      );
      expect(patch.mutationOps.single.value, 16384);

      final merged = applyMutationOps(desktopServerState, patch.mutationOps);
      final providers = merged['providers'] as Map<String, dynamic>;
      final openaiOverrides =
          (providers['openai'] as Map)['modelOverrides'] as Map<String, dynamic>;
      expect((openaiOverrides['gpt-5'] as Map)['maxTokens'], 16384);
      expect((openaiOverrides['gpt-4o'] as Map)['name'], 'GPT-4o Custom');
      expect(providers.containsKey('provider-b'), isTrue);
    });

    test('adding and removing a single model on custom provider preserves concurrently added Provider B', () {
      final phoneSnapshot = <String, dynamic>{
        'providers': {
          'provider-a': {
            'displayName': 'Provider A',
            'baseURL': 'https://a.example/v1',
            'models': [
              {'id': 'm1', 'name': 'M1', 'reasoningEfforts': false, 'input': ['text']},
            ],
          },
        },
      };

      final desktopServerState = <String, dynamic>{
        'providers': {
          'provider-a': {
            'displayName': 'Provider A',
            'baseURL': 'https://a-updated-on-desktop.example/v1',
            'models': [
              {'id': 'm1', 'name': 'M1', 'reasoningEfforts': false, 'input': ['text']},
            ],
          },
          'provider-b': {
            'displayName': 'Provider B',
            'baseURL': 'https://b.example/v1',
          },
        },
      };

      final addPatch = codec.encodeModelMutation(
        providerId: 'provider-a',
        model: const ProviderModelProfile(
          id: 'm2',
          displayName: 'M2',
          contextWindow: 128000,
          maxTokens: 8192,
          reasoningEnabled: false,
          supportsImage: true,
        ),
        isBuiltinProvider: false,
        currentNamespaceValue: phoneSnapshot,
      );

      expect(addPatch.replaceNamespace, isFalse);
      expect(addPatch.mutationOps.length, 1);
      expect(addPatch.mutationOps.single.kind, FormMutationOpKind.set);
      expect(addPatch.mutationOps.single.path, ['providers', 'provider-a', 'models']);

      final afterAdd = applyMutationOps(desktopServerState, addPatch.mutationOps);
      final provA = (afterAdd['providers'] as Map)['provider-a'] as Map;
      // Desktop's baseURL change on provider-a AND desktop's new provider-b are BOTH preserved!
      expect(provA['baseURL'], 'https://a-updated-on-desktop.example/v1');
      expect((provA['models'] as List).map((e) => (e as Map)['id']).toList(), ['m1', 'm2']);
      expect((afterAdd['providers'] as Map).containsKey('provider-b'), isTrue);

      // Removing m2 leaves m1, desktop's baseURL, and provider-b intact
      final removePatch = codec.encodeModelRemoval(
        providerId: 'provider-a',
        modelId: 'm2',
        currentNamespaceValue: afterAdd,
      );
      expect(removePatch.replaceNamespace, isFalse);
      expect(removePatch.mutationOps.length, 1);
      expect(removePatch.mutationOps.single.path, ['providers', 'provider-a', 'models']);

      final afterRemove = applyMutationOps(afterAdd, removePatch.mutationOps);
      final provAAfter = (afterRemove['providers'] as Map)['provider-a'] as Map;
      expect((provAAfter['models'] as List).map((e) => (e as Map)['id']).toList(), ['m1']);
      expect((afterRemove['providers'] as Map).containsKey('provider-b'), isTrue);
    });

    test('encodeModelRemoval unsets only target override when siblings exist, and unsets container when empty', () {
      final multiOverridesRoot = <String, dynamic>{
        'providers': {
          'openai': {
            'modelOverrides': {
              'gpt-5': {'name': 'GPT-5'},
              'gpt-4o': {'name': 'GPT-4o'},
            },
          },
          'provider-b': {'baseURL': 'https://b.example/v1'},
        },
      };

      final removeOne = codec.encodeModelRemoval(
        providerId: 'openai',
        modelId: 'gpt-5',
        currentNamespaceValue: multiOverridesRoot,
      );
      expect(removeOne.replaceNamespace, isFalse);
      expect(removeOne.usedPerModelOverrides, isTrue);
      expect(removeOne.mutationOps.length, 1);
      expect(removeOne.mutationOps.single.kind, FormMutationOpKind.unset);
      expect(
        removeOne.mutationOps.single.path,
        ['providers', 'openai', 'modelOverrides', 'gpt-5'],
      );

      final afterOne = applyMutationOps(multiOverridesRoot, removeOne.mutationOps);
      final remainingOv = ((afterOne['providers'] as Map)['openai'] as Map)['modelOverrides'] as Map;
      expect(remainingOv.keys.toList(), ['gpt-4o']);
      expect((afterOne['providers'] as Map).containsKey('provider-b'), isTrue);

      final removeLast = codec.encodeModelRemoval(
        providerId: 'openai',
        modelId: 'gpt-4o',
        currentNamespaceValue: afterOne,
      );
      expect(removeLast.replaceNamespace, isFalse);
      expect(removeLast.mutationOps.single.kind, FormMutationOpKind.unset);
      expect(removeLast.mutationOps.single.path, ['providers', 'openai', 'modelOverrides']);

      final afterLast = applyMutationOps(afterOne, removeLast.mutationOps);
      expect(
        ((afterLast['providers'] as Map)['openai'] as Map).containsKey('modelOverrides'),
        isFalse,
      );
    });

    test('legacy list-shaped customProviders safely falls back to replaceNamespace: true', () {
      final legacyListRoot = <String, dynamic>{
        'customProviders': [
          {
            'id': 'legacy-relay',
            'baseURL': 'https://legacy.example/v1',
            'models': [
              {'id': 'm1', 'name': 'M1', 'reasoningEfforts': false, 'input': ['text']},
            ],
          },
        ],
      };

      final patch = codec.encodeModelMutation(
        providerId: 'legacy-relay',
        model: const ProviderModelProfile(id: 'm2', displayName: 'M2'),
        isBuiltinProvider: false,
        currentNamespaceValue: legacyListRoot,
      );
      expect(patch.isValid, isTrue);
      expect(patch.replaceNamespace, isTrue);
      expect(patch.mutationOps, isEmpty);
      expect(patch.replacementValue, isNotNull);
    });

    test('encodeProviderRemoval emits unset op without touching sibling providers', () {
      final serverState = <String, dynamic>{
        'providers': {
          'provider-a': {'apiKeyEnv': 'KEY_A', 'baseURL': 'https://a.example/v1'},
          'provider-b': {'apiKeyEnv': 'KEY_B', 'baseURL': 'https://b.example/v1'},
        },
      };

      final del = codec.encodeProviderRemoval(
        providerId: 'provider-a',
        currentNamespaceValue: serverState,
      );
      expect(del.changed, isTrue);
      expect(del.replaceNamespace, isFalse);
      expect(del.removedCredentialEnvRef, 'KEY_A');
      expect(del.mutationOps.length, 1);
      expect(del.mutationOps.single.kind, FormMutationOpKind.unset);
      expect(del.mutationOps.single.path, ['providers', 'provider-a']);

      final afterDel = applyMutationOps(serverState, del.mutationOps);
      expect((afterDel['providers'] as Map).keys.toList(), ['provider-b']);
    });
  });

  group('DshRegistryUpdate concurrent race, fastest-source memory & descriptor injection', () {
    setUp(() {
      DshRegistryUpdate.resetPreferredSourceCache();
    });

    tearDown(() {
      DshRegistryUpdate.resetPreferredSourceCache();
    });

    test('mirror wins quickly when primary registry stalls, then fastest mirror is memorized for subsequent checks', () async {
      final calledHosts = <String>[];
      final sw = Stopwatch()..start();

      final service = DshRegistryUpdate(
        budget: const Duration(milliseconds: 1200),
        hedgeDelay: const Duration(milliseconds: 40),
        fetch: (uri, _) async {
          calledHosts.add(uri.host);
          if (uri.host == 'registry.npmjs.org') {
            // Simulate China network stall on npmjs (never completes before budget)
            return Completer<AppUpdateHttpResponse>().future;
          }
          await Future<void>.delayed(const Duration(milliseconds: 5));
          return _jsonResponse({'latest': '0.3.0-rc.5', 'next': '0.3.0-rc.6'});
        },
      );

      final first = await service.check('0.3.0-rc.2');
      sw.stop();

      expect(first.error, isNull);
      expect(first.hasUpdate, isTrue);
      expect(first.recommendedVersion, '0.3.0-rc.6');
      // Must finish well under the 1200ms primary timeout budget!
      expect(sw.elapsedMilliseconds, lessThan(500));
      expect(calledHosts, ['registry.npmjs.org', 'registry.npmmirror.com']);
      expect(
        DshRegistryUpdate.preferredSourceHostFor('@deepseek-ai/dsh'),
        'registry.npmmirror.com',
      );

      // Second check immediately reuses memorized fastest mirror without hitting npmjs
      calledHosts.clear();
      final second = await service.check('0.3.0-rc.2');
      expect(second.error, isNull);
      expect(second.recommendedVersion, '0.3.0-rc.6');
      expect(calledHosts, ['registry.npmmirror.com']);
    });

    test('hedgeDelay Duration.zero races both registries simultaneously and ignores slower failure', () async {
      final launched = <String>[];
      final slowPrimary = Completer<AppUpdateHttpResponse>();

      final service = DshRegistryUpdate(
        budget: const Duration(milliseconds: 800),
        hedgeDelay: Duration.zero,
        fetch: (uri, _) {
          launched.add(uri.host);
          if (uri.host == 'registry.npmjs.org') {
            return slowPrimary.future;
          }
          return Future<AppUpdateHttpResponse>.delayed(
            const Duration(milliseconds: 10),
            () => _jsonResponse({'latest': '0.4.0'}),
          );
        },
      );

      final result = await service.check('0.3.0');
      expect(result.error, isNull);
      expect(result.hasUpdate, isTrue);
      expect(result.recommendedVersion, '0.4.0');
      expect(launched, containsAll(['registry.npmjs.org', 'registry.npmmirror.com']));

      // Completing the losing primary future later with an error must not throw unhandled exceptions
      slowPrimary.completeError(StateError('late primary failure'));
      await Future<void>.delayed(const Duration(milliseconds: 10));
    });

    test('injecting custom KernelRuntimeDescriptor and AgentKernelPort removes DSH package/display hardcoding', () async {
      const altDescriptor = KernelRuntimeDescriptor(
        kernelId: 'alt-agent',
        displayName: 'Alt Agent Runtime',
        shortName: 'AltCore',
        versionSpec: '@acme/alt-agent@1.2.3',
        configPathHint: '~/.alt-agent/config.json',
        installGuide: 'npm i -g @acme/alt-agent',
      );
      final requestedUris = <Uri>[];

      final byDescriptor = DshRegistryUpdate(
        descriptor: altDescriptor,
        fetch: (uri, _) async {
          requestedUris.add(uri);
          return _jsonResponse({'latest': '2.1.0'});
        },
      );

      final ok = await byDescriptor.check('2.0.0');
      expect(ok.error, isNull);
      expect(ok.hasUpdate, isTrue);
      expect(ok.recommendedVersion, '2.1.0');
      expect(requestedUris.single.path, '/-/package/%40acme%2Falt-agent/dist-tags');

      // Invalid version message uses injected descriptor shortName
      final badVersion = await byDescriptor.check('unknown');
      expect(badVersion.error, contains('AltCore'));
      expect(badVersion.error, isNot(contains('DSH')));

      // Offline error via injected AgentKernelPort uses injected shortName & canonical source order
      const altKernel = _CustomAltKernelPort(altDescriptor);
      final offline = DshRegistryUpdate(
        kernel: altKernel,
        fetch: (_, __) async => throw StateError('offline'),
      );
      final failed = await offline.check('2.0.0');
      expect(failed.error, contains('无法核对 AltCore 更新'));
      expect(failed.error, contains('官方 npm：连接失败；备用来源：连接失败'));

      // Empty versionSpec returns descriptive error without making network calls
      var fetchCount = 0;
      final noPkgService = DshRegistryUpdate(
        descriptor: const KernelRuntimeDescriptor(
          kernelId: 'local-only',
          displayName: 'Local Engine',
          shortName: 'LocalEng',
          configPathHint: '~/.local-eng/config.json',
          installGuide: 'manual',
        ),
        fetch: (_, __) async {
          fetchCount += 1;
          return _jsonResponse({'latest': '1.0.0'});
        },
      );
      final noPkgRes = await noPkgService.check('1.0.0');
      expect(noPkgRes.error, contains('LocalEng'));
      expect(fetchCount, 0);
    });
  });
}
