import '../kernel_models.dart';

/// Canonical runtime descriptor for DeepSeek Harness (`@deepseek-ai/dsh`).
const KernelRuntimeDescriptor kDshRuntimeDescriptor = KernelRuntimeDescriptor(
  kernelId: 'dsh',
  displayName: 'DeepSeek Harness (DSH)',
  shortName: 'DSH',
  versionSpec: '@deepseek-ai/dsh',
  defaultCoreVersion: '0.2.2-rc.5',
  configPathHint: '~/.dsh/settings.json',
  installGuide: 'npm install -g @deepseek-ai/dsh && dsh web',
  defaultPort: 3080,
  supportsLocalContainer: true,
  bridgePackageName: 'dsh-gbridge',
  lanTokenPathHint: '~/.dsh/gbridge-lan-token',
  presetPatchYamlPlaceholder:
      '- insert:\n    - id: preset-my-agent\n      name: \'@deepseek-ai/dsh-agent-preset\'\n      ...',
  accountDisplayName: 'DeepSeek',
  accountBadgeLabel: 'DS',
  desktopAppDisplayName: 'DeepSeek Harness',
  cliBinaryName: 'dsh',
  desktopProfilePathHint: '~/.dsh/profiles/desktop',
);

/// Full capability matrix advertised by the DSH adapter so the App unlocks all
/// deep DSH optimizations (including Mini-App RPC tools, hot preview, offline
/// validator, and skill auto-seeding) while keeping UI/state kernel-agnostic.
const KernelCapabilities kDshRuntimeCapabilities = KernelCapabilities(
  workspaceSearch: true,
  streamingFollow: true,
  turnQueueSteer: true,
  subagentStreams: true,
  dynamicModules: true,
  schemaSettings: true,
  localContainer: true,
  mcpServers: true,
  scheduledTasks: true,
  sessionGoals: true,
  encryptedCredentialVault: true,
  sduiExtensions: true,
  miniAppRpcTools: true,
  miniAppHotPreview: true,
  miniAppOfflineValidator: true,
  miniAppSkillAutoSeed: true,
);

/// DSH runtime identity and version metadata helpers.
class DshRuntimeDescriptor {
  const DshRuntimeDescriptor._();

  static const KernelRuntimeDescriptor descriptor = kDshRuntimeDescriptor;
  static const KernelCapabilities capabilities = kDshRuntimeCapabilities;

  /// Canonical npm package scope for DSH core.
  static const String packageName = '@deepseek-ai/dsh';

  /// Fallback core version when native/host metadata omits one.
  static const String defaultCoreVersion = '0.2.2-rc.5';

  /// Canonical companion bridge package name.
  static const String bridgePackageName = 'dsh-gbridge';

  /// Default local configuration directory name under user home.
  static const String localConfigDirName = '.dsh';

  static final RegExp _windowsDriveAbsPattern = RegExp(r'^[A-Za-z]:[\\/]');

  /// Resolves the local DSH base directory from [environment] (`DSH_HOME` takes
  /// precedence over `HOME` / `USERPROFILE` + `.dsh`).
  ///
  /// Returns `null` if the resolved path is missing, empty, contains NUL bytes,
  /// or is not an absolute filesystem path.
  static String? resolveLocalBaseDir({Map<String, String>? environment}) {
    final env = environment;
    if (env == null || env.isEmpty) return null;

    final rawDshHome = env['DSH_HOME'];
    if (rawDshHome != null) {
      if (rawDshHome.contains('\u0000')) return null;
      final trimmedDshHome = rawDshHome.trim();
      if (trimmedDshHome.isNotEmpty) {
        return _validateAbsolutePath(trimmedDshHome);
      }
    }

    final rawHome = env['HOME'];
    if (rawHome != null) {
      if (rawHome.contains('\u0000')) return null;
      final trimmedHome = rawHome.trim();
      if (trimmedHome.isNotEmpty) {
        return _appendLocalConfigDir(_validateAbsolutePath(trimmedHome));
      }
    }

    final rawUserProfile = env['USERPROFILE'];
    if (rawUserProfile != null) {
      if (rawUserProfile.contains('\u0000')) return null;
      final trimmedProfile = rawUserProfile.trim();
      if (trimmedProfile.isNotEmpty) {
        return _appendLocalConfigDir(_validateAbsolutePath(trimmedProfile));
      }
    }

    return null;
  }

  static String? _validateAbsolutePath(String candidate) {
    if (candidate.isEmpty || candidate.contains('\u0000')) return null;
    final isAbs = candidate.startsWith('/') ||
        candidate.startsWith(r'\\') ||
        _windowsDriveAbsPattern.hasMatch(candidate);
    if (!isAbs) return null;
    return candidate;
  }

  static String? _appendLocalConfigDir(String? homeDir) {
    if (homeDir == null) return null;
    var stripped = homeDir;
    while (stripped.length > 1 &&
        (stripped.endsWith('/') || stripped.endsWith('\\'))) {
      if (stripped.length == 3 && stripped[1] == ':') break;
      stripped = stripped.substring(0, stripped.length - 1);
    }
    if (stripped.endsWith('/') || stripped.endsWith('\\')) {
      return '$stripped$localConfigDirName';
    }
    final sep =
        stripped.contains('\\') && !stripped.contains('/') ? '\\' : '/';
    return '$stripped$sep$localConfigDirName';
  }
}
