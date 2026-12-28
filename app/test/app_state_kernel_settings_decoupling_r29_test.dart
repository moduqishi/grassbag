import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/kernel/dsh/dsh_kernel_adapter.dart';
import 'package:grassbag/kernel/dsh/dsh_settings_port.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/loopback_http.dart';

/// Custom non-DSH settings port using completely distinct namespace names and
/// wire field keys to prove end-to-end decoupling in [AppState] and
/// [GrassBagController].
class _AltKernelSettingsPort
    implements
        KernelSettingsPort,
        KernelSettingsFieldCodec,
        KernelSettingsPreferenceFieldCodec {
  const _AltKernelSettingsPort();

  static const String nsConversation = 'alt-conv';
  static const String nsTheme = 'alt-appearance';
  static const String nsPermissions = 'alt-security';
  static const String nsPresetRegistry = 'alt-profiles';

  static const String keyBusyEnter = 'streamEnterAction';
  static const String keyChatFontSize = 'bodyTextPt';
  static const String keyCodeFontSize = 'monoTextPt';
  static const String keyDefaultPermission = 'defaultPolicy';
  static const String keySelectedPreset = 'activeProfile';

  @override
  String namespaceFor(SettingsDomain domain) => switch (domain) {
        SettingsDomain.conversation => nsConversation,
        SettingsDomain.theme => nsTheme,
        SettingsDomain.permissions => nsPermissions,
        SettingsDomain.presetRegistry => nsPresetRegistry,
        _ => 'alt-${domain.name}',
      };

  @override
  SettingsDomain? domainForNamespace(String namespaceId) =>
      switch (namespaceId.trim()) {
        nsConversation => SettingsDomain.conversation,
        nsTheme => SettingsDomain.theme,
        nsPermissions => SettingsDomain.permissions,
        nsPresetRegistry => SettingsDomain.presetRegistry,
        _ => null,
      };

  @override
  String dynamicOptionKey(SettingsDomain domain, String fieldKey) =>
      '${namespaceFor(domain)}.$fieldKey';

  @override
  List<String> get conversationSectionNamespaces =>
      const [nsConversation, nsTheme];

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
  int readConfiguredMcpServerCount(Map<String, dynamic>? namespaceValue) => 0;

  @override
  bool readSessionTelemetryEnabled(Map<String, dynamic>? namespaceValue) =>
      namespaceValue?['telemetryOptIn'] == true;

  @override
  Map<String, dynamic> buildSessionTelemetryTogglePatch(bool enabled) =>
      <String, dynamic>{'telemetryOptIn': enabled};

  @override
  String? readDefaultPermissionPreset(Map<String, dynamic>? namespaceValue) {
    final raw = namespaceValue?[keyDefaultPermission];
    if (raw is! String) return null;
    final trimmed = raw.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  @override
  String get defaultPermissionPresetOptionKey =>
      dynamicOptionKey(SettingsDomain.permissions, keyDefaultPermission);

  @override
  String get defaultPresetOptionKey =>
      dynamicOptionKey(SettingsDomain.presetRegistry, keySelectedPreset);

  @override
  String readBusyEnterMode(Map<String, dynamic>? namespaceValue) {
    final raw = namespaceValue?[keyBusyEnter]?.toString().trim().toLowerCase();
    return raw == 'steer' ? 'steer' : 'queue';
  }

  @override
  Map<String, dynamic> buildBusyEnterModePatch(String mode) {
    final normalized =
        mode.trim().toLowerCase() == 'steer' ? 'steer' : 'queue';
    return <String, dynamic>{keyBusyEnter: normalized};
  }

  @override
  int readChatFontSize(Map<String, dynamic>? namespaceValue) {
    final raw = namespaceValue?[keyChatFontSize];
    final parsed =
        raw is num ? raw.round() : int.tryParse(raw?.toString().trim() ?? '');
    return (parsed ?? 14).clamp(12, 20);
  }

  @override
  int readCodeFontSize(Map<String, dynamic>? namespaceValue) {
    final raw = namespaceValue?[keyCodeFontSize];
    final parsed =
        raw is num ? raw.round() : int.tryParse(raw?.toString().trim() ?? '');
    return (parsed ?? 12).clamp(10, 16);
  }

  @override
  Map<String, dynamic> buildDefaultPermissionPresetPatch(String presetId) =>
      <String, dynamic>{keyDefaultPermission: presetId};

  @override
  String? readSelectedDefaultPreset(Map<String, dynamic>? namespaceValue) {
    final raw = namespaceValue?[keySelectedPreset];
    if (raw is! String) return null;
    final trimmed = raw.trim();
    return trimmed.isEmpty ? null : trimmed;
  }
}

/// Minimal [KernelSettingsPort] implementing neither codec interface, verifying
/// backward-compatible canonical fallbacks on [KernelSettingsPortFieldAccessors].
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

class _AltKernelAdapter implements AgentKernelPort {
  const _AltKernelAdapter();

  @override
  KernelSettingsPort get settingsPort => const _AltKernelSettingsPort();

  @override
  KernelRuntimeDescriptor get descriptor => const KernelRuntimeDescriptor(
        kernelId: 'alt-kernel',
        displayName: 'Alt Kernel',
        shortName: 'AltKernel',
        versionSpec: '@alt/kernel',
        defaultCoreVersion: '2.0.0-alt',
        configPathHint: '~/.alt-kernel/config.toml',
        installGuide: 'brew install alt-kernel',
        bridgePackageName: 'alt-bridge',
      );

  @override
  KernelCapabilities get capabilities => DshKernelAdapter.instance.capabilities;

  @override
  KernelAuthPolicy get authPolicy => DshKernelAdapter.instance.authPolicy;

  @override
  KernelBundlePolicy get bundlePolicy => DshKernelAdapter.instance.bundlePolicy;

  @override
  SchemaNormalizerPort get schemaNormalizer =>
      DshKernelAdapter.instance.schemaNormalizer;

  @override
  ProviderCodecPort get providerCodec =>
      DshKernelAdapter.instance.providerCodec;

  @override
  InteractionKind classifyInteractionKind(String wireKind) =>
      DshKernelAdapter.instance.classifyInteractionKind(wireKind);

  @override
  String wireKindForInteraction(InteractionKind kind) =>
      DshKernelAdapter.instance.wireKindForInteraction(kind);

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
      DshKernelAdapter.instance.decodeRuntimeModuleApproval(
        interactionId: interactionId,
        wireKind: wireKind,
        payload: payload,
        sessionId: sessionId,
        subagentLabel: subagentLabel,
        defaultModuleName: defaultModuleName,
        defaultSummary: defaultSummary,
      );

  @override
  List<RuntimeDynamicModuleEntry> decodeDynamicModules(
    Map<String, dynamic> rawResponse,
  ) =>
      DshKernelAdapter.instance.decodeDynamicModules(rawResponse);

  @override
  String formatSavingLabel({
    required bool saving,
    required bool dirty,
    required String submitLabel,
  }) =>
      DshKernelAdapter.instance.formatSavingLabel(
        saving: saving,
        dirty: dirty,
        submitLabel: submitLabel,
      );

  @override
  String formatSaveErrorTitle() =>
      DshKernelAdapter.instance.formatSaveErrorTitle();

  @override
  String formatDeleteEntryMessage() =>
      DshKernelAdapter.instance.formatDeleteEntryMessage();
}

Future<void> _until(bool Function() ready) async {
  for (var i = 0; i < 150; i++) {
    if (ready()) return;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  expect(ready(), isTrue);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('KernelSettingsPreferenceFieldCodec & DshSettingsPort (R29-A1)', () {
    const KernelSettingsPort dshPort = DshSettingsPort.instance;
    const KernelSettingsPort altPort = _AltKernelSettingsPort();
    const KernelSettingsPort barePort = _BareSettingsPort();

    test('DshSettingsPort encodes and decodes busyEnter, font sizes, and defaults', () {
      expect(dshPort.readBusyEnterMode(null), 'queue');
      expect(dshPort.readBusyEnterMode(const {}), 'queue');
      expect(dshPort.readBusyEnterMode(const {'busyEnter': 'STEER'}), 'steer');
      expect(dshPort.readBusyEnterMode(const {'busyEnter': 'other'}), 'queue');
      expect(
        dshPort.buildBusyEnterModePatch('steer'),
        equals(<String, dynamic>{'busyEnter': 'steer'}),
      );
      expect(
        dshPort.buildBusyEnterModePatch('anything-else'),
        equals(<String, dynamic>{'busyEnter': 'queue'}),
      );

      expect(dshPort.readChatFontSize(null), 14);
      expect(dshPort.readChatFontSize(const {'fontSize': 18}), 18);
      expect(dshPort.readChatFontSize(const {'fontSize': 17.6}), 18);
      expect(dshPort.readChatFontSize(const {'fontSize': '15'}), 15);
      expect(dshPort.readChatFontSize(const {'fontSize': 99}), 20);
      expect(dshPort.readChatFontSize(const {'fontSize': 4}), 12);

      expect(dshPort.readCodeFontSize(null), 12);
      expect(dshPort.readCodeFontSize(const {'codeFontSize': 14}), 14);
      expect(dshPort.readCodeFontSize(const {'codeFontSize': '13'}), 13);
      expect(dshPort.readCodeFontSize(const {'codeFontSize': 24}), 16);
      expect(dshPort.readCodeFontSize(const {'codeFontSize': 6}), 10);

      expect(
        dshPort.buildDefaultPermissionPresetPatch('workspace-write'),
        equals(<String, dynamic>{'defaultPreset': 'workspace-write'}),
      );

      expect(dshPort.readSelectedDefaultPreset(null), isNull);
      expect(dshPort.readSelectedDefaultPreset(const {}), isNull);
      expect(
        dshPort.readSelectedDefaultPreset(const {'selectedDefault': '   '}),
        isNull,
      );
      expect(
        dshPort.readSelectedDefaultPreset(const {'selectedDefault': ' coder '}),
        'coder',
      );
    });

    test('custom alt port and bare fallback port behave polymorphically', () {
      const altKernel = _AltKernelAdapter();
      expect(
        altKernel.resolveConversationBusyEnterMode(
          const {_AltKernelSettingsPort.keyBusyEnter: 'steer'},
        ),
        'steer',
      );
      expect(
        altPort.buildBusyEnterModePatch('steer'),
        equals(<String, dynamic>{_AltKernelSettingsPort.keyBusyEnter: 'steer'}),
      );
      expect(
        altPort.readChatFontSize(
          const {_AltKernelSettingsPort.keyChatFontSize: 19},
        ),
        19,
      );
      expect(
        altPort.readCodeFontSize(
          const {_AltKernelSettingsPort.keyCodeFontSize: 15},
        ),
        15,
      );
      expect(
        altPort.buildDefaultPermissionPresetPatch('workspace-write'),
        equals(<String, dynamic>{
          _AltKernelSettingsPort.keyDefaultPermission: 'workspace-write',
        }),
      );
      expect(
        altPort.readSelectedDefaultPreset(
          const {_AltKernelSettingsPort.keySelectedPreset: 'researcher'},
        ),
        'researcher',
      );

      // Bare fallback preserves canonical wire keys without implementing codec.
      expect(barePort.readBusyEnterMode(const {'busyEnter': 'steer'}), 'steer');
      expect(
        barePort.buildBusyEnterModePatch('steer'),
        equals(<String, dynamic>{'busyEnter': 'steer'}),
      );
      expect(barePort.readChatFontSize(const {'fontSize': 16}), 16);
      expect(barePort.readCodeFontSize(const {'codeFontSize': 14}), 14);
      expect(
        barePort.buildDefaultPermissionPresetPatch('read-only'),
        equals(<String, dynamic>{'defaultPreset': 'read-only'}),
      );
      expect(
        barePort.readSelectedDefaultPreset(const {'selectedDefault': 'std'}),
        'std',
      );
    });
  });

  group('AppState & GrassBagController end-to-end decoupling (R29-A1)', () {
    test('(1) busyEnterMode, chatFontSize, and codeFontSize use custom non-DSH namespaces & keys', () {
      const altKernel = _AltKernelAdapter();
      const state = GrassBagAppState(
        kernel: altKernel,
        dshNamespaces: [
          DshSettingsNamespace(
            ns: _AltKernelSettingsPort.nsConversation,
            title: 'Alt Conv',
            subtitle: '',
            group: '对话',
            revision: 1,
            schema: <String, dynamic>{},
            value: <String, dynamic>{
              _AltKernelSettingsPort.keyBusyEnter: 'steer',
            },
          ),
          DshSettingsNamespace(
            ns: _AltKernelSettingsPort.nsTheme,
            title: 'Alt Theme',
            subtitle: '',
            group: '外观',
            revision: 1,
            schema: <String, dynamic>{},
            value: <String, dynamic>{
              _AltKernelSettingsPort.keyChatFontSize: 18,
              _AltKernelSettingsPort.keyCodeFontSize: 15,
            },
          ),
          // Decoy DSH namespaces must be ignored when altKernel is active.
          DshSettingsNamespace(
            ns: DshSettingsPort.nsConversation,
            title: 'DSH Conv',
            subtitle: '',
            group: '对话',
            revision: 1,
            schema: <String, dynamic>{},
            value: <String, dynamic>{'busyEnter': 'queue'},
          ),
          DshSettingsNamespace(
            ns: DshSettingsPort.nsChatDisplay,
            title: 'DSH Theme',
            subtitle: '',
            group: '外观',
            revision: 1,
            schema: <String, dynamic>{},
            value: <String, dynamic>{'fontSize': 12, 'codeFontSize': 10},
          ),
        ],
      );

      expect(state.busyEnterMode, 'steer');
      expect(state.chatFontSize, 18);
      expect(state.codeFontSize, 15);
    });

    test('(2)-(6) _hydrateDomains, _leaveTemporaryOptions, _writePermissionDefault, patchDshNamespace guard, and setBusyEnterMode operate end-to-end on custom non-DSH kernel', () async {
      SharedPreferences.setMockInitialValues({});
      GrassBagController.disableAutoAppUpdateCheck = true;
      GrassBagController.allowLoopbackRemoteForTest = true;
      final prevOverrides = HttpOverrides.current;
      HttpOverrides.global = LoopbackHttpOverrides();
      addTearDown(() {
        GrassBagController.disableAutoAppUpdateCheck = false;
        GrassBagController.allowLoopbackRemoteForTest = false;
        HttpOverrides.global = prevOverrides;
      });

      final patchLog = <Map<String, dynamic>>[];
      Completer<void>? holdNextPatch;
      var currentPermPolicy = 'workspace-write';
      var currentBusyEnter = 'queue';
      var currentPresetProfile = 'coder';

      List<Map<String, dynamic>> buildNamespacesPayload() => [
            {
              'ns': _AltKernelSettingsPort.nsPresetRegistry,
              'title': 'Alt Profiles',
              'subtitle': '',
              'group': '预设',
              'revision': 2,
              'writable': true,
              'schema': <String, dynamic>{},
              'value': <String, dynamic>{
                _AltKernelSettingsPort.keySelectedPreset: currentPresetProfile,
              },
            },
            {
              'ns': _AltKernelSettingsPort.nsPermissions,
              'title': 'Alt Security',
              'subtitle': '',
              'group': '权限',
              'revision': 3,
              'writable': true,
              'schema': <String, dynamic>{},
              'value': <String, dynamic>{
                _AltKernelSettingsPort.keyDefaultPermission: currentPermPolicy,
              },
            },
            {
              'ns': _AltKernelSettingsPort.nsConversation,
              'title': 'Alt Conv',
              'subtitle': '',
              'group': '对话',
              'revision': 4,
              'writable': true,
              'schema': <String, dynamic>{},
              'value': <String, dynamic>{
                _AltKernelSettingsPort.keyBusyEnter: currentBusyEnter,
              },
            },
          ];

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        if (holdNextPatch != null && !holdNextPatch!.isCompleted) {
          holdNextPatch!.complete();
        }
        await server.close(force: true);
      });

      server.listen((req) async {
        final path = req.uri.path;
        if (path.endsWith('/stream') &&
            WebSocketTransformer.isUpgradeRequest(req)) {
          final ws = await WebSocketTransformer.upgrade(req);
          ws.listen((raw) {
            final msg = jsonDecode(raw as String);
            if (msg['op'] == 'hello') {
              ws.add(jsonEncode({
                'op': 'welcome',
                'v': 1,
                'bootId': 'r29-alt-kernel',
                'currentSeq': 1,
                'pendingInteractions': [],
              }));
            } else if (msg['op'] == 'ping') {
              ws.add(jsonEncode({'op': 'pong', 'id': msg['id']}));
            }
          });
          return;
        }

        Map<String, Object?> responseJson = {'v': 1, 'ok': true};
        if (path.endsWith('/capabilities')) {
          responseJson = {
            'v': 1,
            'bridgeVersion': '0.2.0',
            'bootId': 'r29-alt-kernel',
            'host': {
              'name': 'Alt Kernel Fixture',
              'platform': 'linux',
              'arch': 'x64',
            },
            'transport': {'wsPath': '/gbridge/v1/stream'},
            'domains': {
              'chat': {
                'ok': true,
                'features': ['streaming', 'turns'],
              },
              'settings': {'ok': true},
            },
          };
        } else if (path.endsWith('/settings/schema')) {
          responseJson = {
            'v': 1,
            'description': {
              'namespaces': buildNamespacesPayload(),
            },
          };
        } else if (path.endsWith('/settings') && req.method == 'PATCH') {
          final body = Map<String, dynamic>.from(
            jsonDecode(await utf8.decoder.bind(req).join()) as Map,
          );
          patchLog.add(body);
          final gate = holdNextPatch;
          if (gate != null) {
            holdNextPatch = null;
            await gate.future;
          }
          final ns = body['ns']?.toString() ?? '';
          final patch = body['patch'] is Map
              ? Map<String, dynamic>.from(body['patch'] as Map)
              : const <String, dynamic>{};
          if (ns == _AltKernelSettingsPort.nsPermissions &&
              patch[_AltKernelSettingsPort.keyDefaultPermission] is String) {
            currentPermPolicy =
                patch[_AltKernelSettingsPort.keyDefaultPermission] as String;
          } else if (ns == _AltKernelSettingsPort.nsConversation &&
              patch[_AltKernelSettingsPort.keyBusyEnter] is String) {
            currentBusyEnter =
                patch[_AltKernelSettingsPort.keyBusyEnter] as String;
          } else if (ns == _AltKernelSettingsPort.nsPresetRegistry &&
              patch[_AltKernelSettingsPort.keySelectedPreset] is String) {
            currentPresetProfile =
                patch[_AltKernelSettingsPort.keySelectedPreset] as String;
          }
          final updated = buildNamespacesPayload()
              .where((item) => item['ns'] == ns)
              .firstOrNull;
          responseJson = {
            'v': 1,
            'ok': true,
            if (updated != null) 'result': updated,
          };
        } else if (path.endsWith('/sessions')) {
          responseJson = {'v': 1, 'sessions': []};
        }

        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode(responseJson));
        await req.response.close();
      });

      final ctrl = GrassBagController();
      addTearDown(ctrl.dispose);
      await Future<void>.delayed(const Duration(milliseconds: 60));

      // Register & bind our custom non-DSH kernel so switchHost() dynamically
      // activates _AltKernelAdapter and _hydrateDomains runs with _AltKernelSettingsPort.
      const altAdapter = _AltKernelAdapter();
      KernelRegistry.register(altAdapter);
      addTearDown(KernelRegistry.resetForTest);

      final host = ctrl.addRemoteHost(
        'http://127.0.0.1:${server.port}',
        name: 'Alt Kernel Fixture',
        kernelId: altAdapter.descriptor.kernelId,
        autoProbe: false,
        silent: true,
      )!;
      await ctrl.switchHost(host.id, awaitConnect: true);

      // (6) _hydrateDomains must hydrate activePresetId & activePermissionId
      // from alt-profiles.activeProfile & alt-security.defaultPolicy.
      await _until(() =>
          ctrl.state.isDshConnected &&
          ctrl.state.dshNamespaces.any(
            (n) => n.ns == _AltKernelSettingsPort.nsPermissions,
          ));
      expect(ctrl.state.activePresetId, 'coder');
      expect(ctrl.state.activePermissionId, 'workspace-write');

      // (2) _leaveTemporaryOptions must read default permission from
      // alt-security.defaultPolicy when permissionTiers has no isDefault tier.
      ctrl.state = ctrl.state.copyWith(
        permissionTiers: const [
          PermissionTier(
            id: 'read-only',
            name: '只读',
            desc: '',
            risky: false,
            isDefault: false,
          ),
          PermissionTier(
            id: 'workspace-write',
            name: '工作区写入',
            desc: '',
            risky: false,
            isDefault: false,
          ),
          PermissionTier(
            id: 'danger-full-access',
            name: '完全权限',
            desc: '',
            risky: true,
            isDefault: false,
          ),
        ],
        activePermissionId: 'workspace-write',
      );
      ctrl.startTemporaryChat();
      expect(ctrl.state.isTemporaryChat, isTrue);
      // Change temporary permission away from ordinary so _leaveTemporaryOptions
      // executes the bounded-ordinary confirmation path reading alt-security.
      ctrl.state = ctrl.state.copyWith(activePermissionId: 'danger-full-access');
      ctrl.startNewChat();
      expect(ctrl.state.isTemporaryChat, isFalse);
      expect(ctrl.state.activePermissionId, 'workspace-write');

      // (3) _writePermissionDefault (via setDefaultPermission) must patch
      // alt-security with {'defaultPolicy': 'read-only'} and verify receipt.
      patchLog.clear();
      final applied = await ctrl.setDefaultPermission('read-only');
      expect(applied, isTrue);
      expect(patchLog, hasLength(1));
      expect(patchLog.single['ns'], _AltKernelSettingsPort.nsPermissions);
      expect(
        patchLog.single['patch'],
        equals(<String, dynamic>{
          _AltKernelSettingsPort.keyDefaultPermission: 'read-only',
        }),
      );
      expect(ctrl.state.activePermissionId, 'read-only');

      // (4) patchDshNamespace optimistic update guard:
      // alt-security MUST NOT optimistically update while in-flight,
      // whereas alt-conv MUST optimistically update while in-flight.
      final permGate = Completer<void>();
      holdNextPatch = permGate;
      final permPatchFuture = ctrl.patchDshNamespace(
        _AltKernelSettingsPort.nsPermissions,
        const {_AltKernelSettingsPort.keyDefaultPermission: 'workspace-write'},
        silent: true,
        skipHydrate: true,
      );
      await _until(() => patchLog.length == 2);
      final inFlightPermValue = ctrl.state.dshNamespaces
          .firstWhere((n) => n.ns == _AltKernelSettingsPort.nsPermissions)
          .value[_AltKernelSettingsPort.keyDefaultPermission];
      expect(
        inFlightPermValue,
        'read-only',
        reason: 'permissions namespace must never apply optimistic UI updates',
      );
      permGate.complete();
      expect(await permPatchFuture, isNull);
      expect(
        ctrl.state.dshNamespaces
            .firstWhere((n) => n.ns == _AltKernelSettingsPort.nsPermissions)
            .value[_AltKernelSettingsPort.keyDefaultPermission],
        'workspace-write',
      );
      expect(ctrl.state.activePermissionId, 'workspace-write');

      final convGate = Completer<void>();
      holdNextPatch = convGate;
      final convPatchFuture = ctrl.patchDshNamespace(
        _AltKernelSettingsPort.nsConversation,
        const {_AltKernelSettingsPort.keyBusyEnter: 'steer'},
        silent: true,
        skipHydrate: true,
      );
      await _until(() => patchLog.length == 3);
      final inFlightConvValue = ctrl.state.dshNamespaces
          .firstWhere((n) => n.ns == _AltKernelSettingsPort.nsConversation)
          .value[_AltKernelSettingsPort.keyBusyEnter];
      expect(
        inFlightConvValue,
        'steer',
        reason: 'non-permission namespaces should still apply optimistic updates',
      );
      convGate.complete();
      expect(await convPatchFuture, isNull);

      // (5) setBusyEnterMode must read & write via alt-conv.streamEnterAction.
      patchLog.clear();
      await ctrl.setBusyEnterMode('queue');
      expect(ctrl.state.busyEnterMode, 'queue');
      expect(patchLog, hasLength(1));
      expect(patchLog.single['ns'], _AltKernelSettingsPort.nsConversation);
      expect(
        patchLog.single['patch'],
        equals(<String, dynamic>{
          _AltKernelSettingsPort.keyBusyEnter: 'queue',
        }),
      );
      final convNsAfter = ctrl.state.dshNamespaces
          .firstWhere((n) => n.ns == _AltKernelSettingsPort.nsConversation);
      expect(
        convNsAfter.value[_AltKernelSettingsPort.keyBusyEnter],
        'queue',
      );
      expect(convNsAfter.value.containsKey('busyEnter'), isFalse);
    });
  });
}
