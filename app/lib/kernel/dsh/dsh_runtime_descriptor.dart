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
}
