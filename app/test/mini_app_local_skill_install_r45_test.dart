import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/kernel/agent_kernel_port.dart';
import 'package:grassbag/kernel/dsh/dsh_kernel_adapter.dart';
import 'package:grassbag/kernel/dsh/dsh_runtime_descriptor.dart';
import 'package:grassbag/kernel/kernel_models.dart';
import 'package:grassbag/ui_adapter/mini_app_ai_skill.dart';
import 'package:grassbag/ui_adapter/mini_app_io_io.dart';

/// Custom non-DSH kernel stub implementing [KernelLocalBaseDirProvider]
/// (e.g. a Pi/Hermes-style runtime resolving `PI_HOME` or `HOME/.pi`).
class _FakePiKernel implements AgentKernelPort, KernelLocalBaseDirProvider {
  const _FakePiKernel();

  static const AgentKernelPort _delegate = DshKernelAdapter.instance;

  @override
  KernelRuntimeDescriptor get descriptor => const KernelRuntimeDescriptor(
        kernelId: 'pi',
        displayName: 'Pi Agent Runtime',
        shortName: 'Pi',
        versionSpec: '@pi-agent/core',
        configPathHint: '~/.pi/config.json',
        installGuide: 'npm install -g @pi-agent/core && pi web',
      );

  @override
  KernelCapabilities get capabilities => _delegate.capabilities;

  @override
  KernelAuthPolicy get authPolicy => _delegate.authPolicy;

  @override
  KernelSettingsPort get settingsPort => _delegate.settingsPort;

  @override
  KernelBundlePolicy get bundlePolicy => _delegate.bundlePolicy;

  @override
  SchemaNormalizerPort get schemaNormalizer => _delegate.schemaNormalizer;

  @override
  ProviderCodecPort get providerCodec => _delegate.providerCodec;

  @override
  InteractionKind classifyInteractionKind(String wireKind) =>
      _delegate.classifyInteractionKind(wireKind);

  @override
  String wireKindForInteraction(InteractionKind kind) =>
      _delegate.wireKindForInteraction(kind);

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
      _delegate.decodeRuntimeModuleApproval(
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
      _delegate.decodeDynamicModules(rawResponse);

  @override
  String formatSavingLabel({
    required bool saving,
    required bool dirty,
    required String submitLabel,
  }) =>
      _delegate.formatSavingLabel(
        saving: saving,
        dirty: dirty,
        submitLabel: submitLabel,
      );

  @override
  String formatSaveErrorTitle() => _delegate.formatSaveErrorTitle();

  @override
  String formatDeleteEntryMessage() => _delegate.formatDeleteEntryMessage();

  @override
  String? resolveLocalBaseDir({Map<String, String>? environment}) {
    final env = environment;
    if (env == null || env.isEmpty) return null;
    final rawPiHome = env['PI_HOME'];
    if (rawPiHome != null) {
      if (rawPiHome.contains('\u0000')) return null;
      final trimmed = rawPiHome.trim();
      if (trimmed.isNotEmpty) {
        return trimmed.startsWith('/') ? trimmed : null;
      }
    }
    final rawHome = env['HOME']?.trim() ?? '';
    if (rawHome.isEmpty || rawHome.contains('\u0000') || !rawHome.startsWith('/')) {
      return null;
    }
    final cleanHome =
        rawHome.length > 1 && rawHome.endsWith('/') ? rawHome.substring(0, rawHome.length - 1) : rawHome;
    return '$cleanHome/.pi';
  }
}

/// Minimal non-DSH kernel stub without [KernelLocalBaseDirProvider], verifying
/// default `null` resolution and graceful degradation.
class _NoLocalDirKernel implements AgentKernelPort {
  const _NoLocalDirKernel();

  static const AgentKernelPort _delegate = DshKernelAdapter.instance;

  @override
  KernelRuntimeDescriptor get descriptor => const KernelRuntimeDescriptor(
        kernelId: 'hermes-remote',
        displayName: 'Hermes Remote Runtime',
        shortName: 'Hermes',
        versionSpec: '@hermes/core',
        configPathHint: 'remote-only',
        installGuide: 'connect to remote Hermes host',
      );

  @override
  KernelCapabilities get capabilities => _delegate.capabilities;

  @override
  KernelAuthPolicy get authPolicy => _delegate.authPolicy;

  @override
  KernelSettingsPort get settingsPort => _delegate.settingsPort;

  @override
  KernelBundlePolicy get bundlePolicy => _delegate.bundlePolicy;

  @override
  SchemaNormalizerPort get schemaNormalizer => _delegate.schemaNormalizer;

  @override
  ProviderCodecPort get providerCodec => _delegate.providerCodec;

  @override
  InteractionKind classifyInteractionKind(String wireKind) =>
      _delegate.classifyInteractionKind(wireKind);

  @override
  String wireKindForInteraction(InteractionKind kind) =>
      _delegate.wireKindForInteraction(kind);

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
      _delegate.decodeRuntimeModuleApproval(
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
      _delegate.decodeDynamicModules(rawResponse);

  @override
  String formatSavingLabel({
    required bool saving,
    required bool dirty,
    required String submitLabel,
  }) =>
      _delegate.formatSavingLabel(
        saving: saving,
        dirty: dirty,
        submitLabel: submitLabel,
      );

  @override
  String formatSaveErrorTitle() => _delegate.formatSaveErrorTitle();

  @override
  String formatDeleteEntryMessage() => _delegate.formatDeleteEntryMessage();
}

bool _tryCreateLink(Link link, String target) {
  try {
    link.createSync(target);
    return true;
  } on FileSystemException {
    // Symlink creation may require elevated privileges on some Windows setups.
    return false;
  }
}

void main() {
  group('DshRuntimeDescriptor.resolveLocalBaseDir', () {
    test('prioritizes DSH_HOME over HOME and USERPROFILE', () {
      expect(
        DshRuntimeDescriptor.resolveLocalBaseDir(
          environment: const <String, String>{
            'DSH_HOME': '/custom/dsh-home',
            'HOME': '/Users/alice',
            'USERPROFILE': r'C:\Users\alice',
          },
        ),
        '/custom/dsh-home',
      );
    });

    test('falls back to HOME/.dsh and USERPROFILE\\.dsh when DSH_HOME is blank', () {
      expect(
        DshRuntimeDescriptor.resolveLocalBaseDir(
          environment: const <String, String>{
            'DSH_HOME': '   ',
            'HOME': '/Users/alice/',
          },
        ),
        '/Users/alice/.dsh',
      );
      expect(
        DshRuntimeDescriptor.resolveLocalBaseDir(
          environment: const <String, String>{
            'HOME': '',
            'USERPROFILE': r'C:\Users\alice\',
          },
        ),
        r'C:\Users\alice\.dsh',
      );
      expect(
        DshRuntimeDescriptor.resolveLocalBaseDir(
          environment: const <String, String>{
            'USERPROFILE': r'C:\',
          },
        ),
        r'C:\.dsh',
      );
      expect(
        DshRuntimeDescriptor.resolveLocalBaseDir(
          environment: const <String, String>{
            'HOME': '/',
          },
        ),
        '/.dsh',
      );
    });

    test('rejects missing, empty, relative, and NUL-containing paths fail-closed', () {
      expect(DshRuntimeDescriptor.resolveLocalBaseDir(), isNull);
      expect(
        DshRuntimeDescriptor.resolveLocalBaseDir(environment: const {}),
        isNull,
      );
      expect(
        DshRuntimeDescriptor.resolveLocalBaseDir(
          environment: const {'DSH_HOME': 'relative/dsh', 'HOME': '/Users/alice'},
        ),
        isNull,
      );
      expect(
        DshRuntimeDescriptor.resolveLocalBaseDir(
          environment: const {'DSH_HOME': '/tmp/bad\u0000dsh', 'HOME': '/Users/alice'},
        ),
        isNull,
      );
      expect(
        DshRuntimeDescriptor.resolveLocalBaseDir(
          environment: const {'HOME': 'relative/home'},
        ),
        isNull,
      );
      expect(
        DshRuntimeDescriptor.resolveLocalBaseDir(
          environment: const {'HOME': '/Users/alice\u0000evil'},
        ),
        isNull,
      );
      expect(
        DshRuntimeDescriptor.resolveLocalBaseDir(
          environment: const {'USERPROFILE': r'Users\relative'},
        ),
        isNull,
      );
    });
  });

  group('AgentKernelPort.resolveLocalBaseDir & DshKernelAdapter delegation', () {
    test('DshKernelAdapter delegates resolveLocalBaseDir via AgentKernelPort', () {
      const AgentKernelPort kernel = DshKernelAdapter.instance;
      expect(
        kernel.resolveLocalBaseDir(
          environment: const <String, String>{
            'DSH_HOME': '/custom/dsh-home',
            'HOME': '/Users/alice',
          },
        ),
        '/custom/dsh-home',
      );
      expect(
        kernel.resolveLocalBaseDir(
          environment: const <String, String>{'HOME': '/Users/alice'},
        ),
        '/Users/alice/.dsh',
      );
      expect(kernel.resolveLocalBaseDir(), isNull);
    });

    test('custom non-DSH kernels resolve their own local dir or safely default to null', () {
      const AgentKernelPort piKernel = _FakePiKernel();
      expect(
        piKernel.resolveLocalBaseDir(
          environment: const <String, String>{
            'PI_HOME': '/custom/pi-home',
            'HOME': '/Users/alice',
          },
        ),
        '/custom/pi-home',
      );
      expect(
        piKernel.resolveLocalBaseDir(
          environment: const <String, String>{'HOME': '/Users/alice/'},
        ),
        '/Users/alice/.pi',
      );

      const AgentKernelPort remoteKernel = _NoLocalDirKernel();
      expect(
        remoteKernel.resolveLocalBaseDir(
          environment: const <String, String>{
            'DSH_HOME': '/should/be/ignored',
            'HOME': '/Users/alice',
          },
        ),
        isNull,
      );
    });
  });

  group('miniAppInstallLocalSkill & GbMiniAppAiSkill.installToLocalKernel hardening', () {
    late Directory tempRoot;

    setUp(() {
      tempRoot = Directory.systemTemp.createTempSync('gb_r45_skill_install_');
    });

    tearDown(() {
      if (tempRoot.existsSync()) {
        tempRoot.deleteSync(recursive: true);
      }
    });

    test('installs into a clean baseDir and atomically overwrites regular SKILL.md without temp leftovers', () async {
      final baseDir = '${tempRoot.path}/custom_kernel_base';
      final first = await miniAppInstallLocalSkill(
        baseDir: baseDir,
        skillName: 'grassbag-miniapp-builder',
        markdown: '# v1\ninitial skill body\n',
      );

      expect(first.ok, isTrue, reason: first.error);
      expect(first.error, isNull);
      expect(first.path, endsWith('/skills/grassbag-miniapp-builder/SKILL.md'));
      expect(File(first.path).readAsStringSync(), '# v1\ninitial skill body\n');
      expect(
        FileSystemEntity.typeSync(first.path, followLinks: false),
        FileSystemEntityType.file,
      );

      final second = await miniAppInstallLocalSkill(
        baseDir: baseDir,
        skillName: 'grassbag-miniapp-builder',
        markdown: '# v2\nupdated skill body\n',
      );

      expect(second.ok, isTrue, reason: second.error);
      expect(second.path, first.path);
      expect(File(second.path).readAsStringSync(), '# v2\nupdated skill body\n');

      final entries = Directory(File(second.path).parent.path).listSync();
      expect(
        entries.map((e) => e.uri.pathSegments.last).toList(),
        <String>['SKILL.md'],
      );
    });

    test('GbMiniAppAiSkill.installToLocalKernel and miniAppInstallLocalKernelSkill honor DshKernelAdapter precedence and HOME fallback', () async {
      final dshHomeDir = '${tempRoot.path}/explicit_dsh_home';
      final homeDir = '${tempRoot.path}/user_home';
      const AgentKernelPort kernel = DshKernelAdapter.instance;

      final dshRes = await GbMiniAppAiSkill.installToLocalKernel(
        kernel: kernel,
        environment: <String, String>{
          'DSH_HOME': dshHomeDir,
          'HOME': homeDir,
        },
      );
      expect(dshRes.ok, isTrue, reason: dshRes.error);
      expect(
        File('$dshHomeDir/skills/${GbMiniAppAiSkill.skillName}/SKILL.md').existsSync(),
        isTrue,
      );
      expect(
        File('$homeDir/.dsh/skills/${GbMiniAppAiSkill.skillName}/SKILL.md').existsSync(),
        isFalse,
      );

      final fallbackRes = await miniAppInstallLocalKernelSkill(
        kernel: kernel,
        skillName: 'custom-skill_1',
        markdown: '# fallback',
        environment: <String, String>{
          'DSH_HOME': '',
          'HOME': homeDir,
        },
      );
      expect(fallbackRes.ok, isTrue, reason: fallbackRes.error);
      expect(
        File('$homeDir/.dsh/skills/custom-skill_1/SKILL.md').readAsStringSync(),
        '# fallback',
      );

      final invalidEnvRes = await GbMiniAppAiSkill.installToLocalKernel(
        kernel: kernel,
        environment: const <String, String>{
          'DSH_HOME': 'relative/path',
          'HOME': '/Users/valid',
        },
      );
      expect(invalidEnvRes.ok, isFalse);
      expect(invalidEnvRes.error, isNotNull);
    });

    test('installs seamlessly for custom non-DSH kernels, explicit overrides, and degrades gracefully when no local dir is available', () async {
      final piHomeDir = '${tempRoot.path}/explicit_pi_home';
      final homeDir = '${tempRoot.path}/pi_user_home';
      final overrideDir = '${tempRoot.path}/override_base';
      const AgentKernelPort piKernel = _FakePiKernel();
      const AgentKernelPort noLocalDirKernel = _NoLocalDirKernel();

      final piExplicitRes = await GbMiniAppAiSkill.installToLocalKernel(
        kernel: piKernel,
        environment: <String, String>{
          'PI_HOME': piHomeDir,
          'HOME': homeDir,
        },
      );
      expect(piExplicitRes.ok, isTrue, reason: piExplicitRes.error);
      expect(
        File('$piHomeDir/skills/${GbMiniAppAiSkill.skillName}/SKILL.md').existsSync(),
        isTrue,
      );

      final piFallbackRes = await miniAppInstallLocalKernelSkill(
        kernel: piKernel,
        skillName: 'pi-skill',
        markdown: '# pi skill',
        environment: <String, String>{'HOME': homeDir},
      );
      expect(piFallbackRes.ok, isTrue, reason: piFallbackRes.error);
      expect(
        File('$homeDir/.pi/skills/pi-skill/SKILL.md').readAsStringSync(),
        '# pi skill',
      );

      // Kernel with no local directory degrades gracefully with structured error.
      final noDirRes = await GbMiniAppAiSkill.installToLocalKernel(
        kernel: noLocalDirKernel,
        environment: <String, String>{
          'DSH_HOME': '${tempRoot.path}/should_not_be_used',
          'HOME': homeDir,
        },
      );
      expect(noDirRes.ok, isFalse);
      expect(noDirRes.error, contains('无法定位本机服务核心目录'));
      expect(
        Directory('${tempRoot.path}/should_not_be_used').existsSync(),
        isFalse,
      );

      // Omitting kernel/override/resolver fails closed (never falls back to DSH).
      final noKernelRes = await GbMiniAppAiSkill.installToLocalKernel(
        environment: <String, String>{
          'DSH_HOME': '${tempRoot.path}/implicit_dsh_forbidden',
          'HOME': homeDir,
        },
      );
      expect(noKernelRes.ok, isFalse);
      expect(noKernelRes.error, contains('无法定位本机服务核心目录'));
      expect(
        Directory('${tempRoot.path}/implicit_dsh_forbidden').existsSync(),
        isFalse,
      );

      // Explicit baseDirOverride and resolveBaseDir callback work without any concrete kernel.
      final overrideRes = await GbMiniAppAiSkill.installToLocalKernel(
        kernel: noLocalDirKernel,
        baseDirOverride: overrideDir,
      );
      expect(overrideRes.ok, isTrue, reason: overrideRes.error);
      expect(
        File('$overrideDir/skills/${GbMiniAppAiSkill.skillName}/SKILL.md').existsSync(),
        isTrue,
      );

      final callbackDir = '${tempRoot.path}/callback_base';
      final callbackRes = await miniAppInstallLocalKernelSkill(
        skillName: 'cb-skill',
        markdown: '# callback',
        environment: <String, String>{'CUSTOM_DIR': callbackDir},
        resolveBaseDir: ({environment}) => environment?['CUSTOM_DIR'],
      );
      expect(callbackRes.ok, isTrue, reason: callbackRes.error);
      expect(
        File('$callbackDir/skills/cb-skill/SKILL.md').readAsStringSync(),
        '# callback',
      );
    });

    test('rejects empty, relative, NUL, parent-traversal, and invalid skillName inputs', () async {
      final invalidBaseDirs = <String>[
        '',
        '   ',
        'relative/dsh',
        './dsh',
        '${tempRoot.path}/bad\u0000dir',
        '${tempRoot.path}/a/../b',
      ];
      for (final badBase in invalidBaseDirs) {
        final res = await miniAppInstallLocalSkill(
          baseDir: badBase,
          skillName: 'valid-skill',
          markdown: '# test',
        );
        expect(res.ok, isFalse, reason: 'Expected rejection for baseDir="$badBase"');
        expect(res.error, isNotNull);
      }

      for (final badName in const <String>['', '///', '...', 'bad\u0000name']) {
        final res = await miniAppInstallLocalSkill(
          baseDir: '${tempRoot.path}/good_base',
          skillName: badName,
          markdown: '# test',
        );
        expect(res.ok, isFalse, reason: 'Expected rejection for skillName="$badName"');
      }

      final fileAsBase = File('${tempRoot.path}/not_a_dir')..writeAsStringSync('x');
      final fileBaseRes = await miniAppInstallLocalSkill(
        baseDir: fileAsBase.path,
        skillName: 'valid-skill',
        markdown: '# test',
      );
      expect(fileBaseRes.ok, isFalse);
    });

    test('rejects symlink baseDir and symlink parent chain escaping outside root', () async {
      final outside = Directory('${tempRoot.path}/outside_target')..createSync();
      final baseLink = Link('${tempRoot.path}/linked_base');
      final parentLink = Link('${tempRoot.path}/linked_parent');
      if (!_tryCreateLink(baseLink, outside.path) ||
          !_tryCreateLink(parentLink, outside.path)) {
        return;
      }

      final baseRes = await miniAppInstallLocalSkill(
        baseDir: baseLink.path,
        skillName: 'escaped-skill',
        markdown: '# pwned',
      );
      expect(baseRes.ok, isFalse);
      expect(baseRes.error, contains('符号链接'));
      expect(Directory('${outside.path}/skills').existsSync(), isFalse);

      final parentRes = await miniAppInstallLocalSkill(
        baseDir: '${parentLink.path}/nested_dsh',
        skillName: 'escaped-skill',
        markdown: '# pwned',
      );
      expect(parentRes.ok, isFalse);
      expect(parentRes.error, contains('符号链接'));
      expect(Directory('${outside.path}/nested_dsh').existsSync(), isFalse);

      // Verify symlink baseDir rejection through neutral AgentKernelPort path too.
      const AgentKernelPort piKernel = _FakePiKernel();
      final kernelLinkRes = await GbMiniAppAiSkill.installToLocalKernel(
        kernel: piKernel,
        environment: <String, String>{'PI_HOME': baseLink.path},
      );
      expect(kernelLinkRes.ok, isFalse);
      expect(kernelLinkRes.error, contains('符号链接'));
      expect(Directory('${outside.path}/skills').existsSync(), isFalse);
    });

    test('rejects symlink skills directory', () async {
      final baseDir = Directory('${tempRoot.path}/base_skills_link')..createSync();
      final outside = Directory('${tempRoot.path}/outside_skills')..createSync();
      final skillsLink = Link('${baseDir.path}/skills');
      if (!_tryCreateLink(skillsLink, outside.path)) return;

      final res = await miniAppInstallLocalSkill(
        baseDir: baseDir.path,
        skillName: 'grassbag-miniapp-builder',
        markdown: '# pwned',
      );
      expect(res.ok, isFalse);
      expect(res.error, contains('符号链接'));
      expect(Directory('${outside.path}/grassbag-miniapp-builder').existsSync(), isFalse);
    });

    test('rejects symlink skills/<name> directory', () async {
      final baseDir = Directory('${tempRoot.path}/base_skill_dir_link')..createSync();
      Directory('${baseDir.path}/skills').createSync();
      final outside = Directory('${tempRoot.path}/outside_skill_dir')..createSync();
      final skillDirLink = Link('${baseDir.path}/skills/grassbag-miniapp-builder');
      if (!_tryCreateLink(skillDirLink, outside.path)) return;

      final res = await miniAppInstallLocalSkill(
        baseDir: baseDir.path,
        skillName: 'grassbag-miniapp-builder',
        markdown: '# pwned',
      );
      expect(res.ok, isFalse);
      expect(res.error, contains('符号链接'));
      expect(File('${outside.path}/SKILL.md').existsSync(), isFalse);
    });

    test('rejects symlink SKILL.md (both existing target and dangling link) without mutating target or leaving temp files', () async {
      final baseDir = Directory('${tempRoot.path}/base_file_link')..createSync();
      final skillDir = Directory('${baseDir.path}/skills/grassbag-miniapp-builder')
        ..createSync(recursive: true);

      final sensitiveFile = File('${tempRoot.path}/sensitive.txt')
        ..writeAsStringSync('DO_NOT_OVERWRITE');
      final skillMdLink = Link('${skillDir.path}/SKILL.md');
      if (!_tryCreateLink(skillMdLink, sensitiveFile.path)) return;

      final existingLinkRes = await miniAppInstallLocalSkill(
        baseDir: baseDir.path,
        skillName: 'grassbag-miniapp-builder',
        markdown: '# overwritten',
      );
      expect(existingLinkRes.ok, isFalse);
      expect(existingLinkRes.error, contains('符号链接'));
      expect(sensitiveFile.readAsStringSync(), 'DO_NOT_OVERWRITE');
      expect(
        skillDir.listSync().map((e) => e.uri.pathSegments.last).toList(),
        <String>['SKILL.md'],
      );

      // Now test dangling symlink SKILL.md
      skillMdLink.deleteSync();
      final danglingTarget = '${tempRoot.path}/nonexistent_outside_file.txt';
      skillMdLink.createSync(danglingTarget);

      final danglingRes = await miniAppInstallLocalSkill(
        baseDir: baseDir.path,
        skillName: 'grassbag-miniapp-builder',
        markdown: '# created-outside',
      );
      expect(danglingRes.ok, isFalse);
      expect(danglingRes.error, contains('符号链接'));
      expect(File(danglingTarget).existsSync(), isFalse);
      expect(
        skillDir.listSync().map((e) => e.uri.pathSegments.last).toList(),
        <String>['SKILL.md'],
      );
    });
  });
}
