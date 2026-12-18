import '../kernel_models.dart';

/// Canonical runtime descriptor for DeepSeek Harness (`@deepseek-ai/dsh`).
const KernelRuntimeDescriptor kDshRuntimeDescriptor = KernelRuntimeDescriptor(
  kernelId: 'dsh',
  displayName: 'DeepSeek Harness (DSH)',
  shortName: 'DSH',
  versionSpec: '@deepseek-ai/dsh',
  configPathHint: '~/.dsh/settings.json',
  installGuide: 'npm install -g @deepseek-ai/dsh && dsh web',
  defaultPort: 3080,
  supportsLocalContainer: true,
  bridgePackageName: 'dsh-gbridge',
  lanTokenPathHint: '~/.dsh/gbridge-lan-token',
  presetPatchYamlPlaceholder:
      '- insert:\n    - id: preset-my-agent\n      name: \'@deepseek-ai/dsh-agent-preset\'\n      ...',
);

/// Full capability matrix advertised by the DSH adapter so the App unlocks all
/// deep DSH optimizations while keeping UI/state kernel-agnostic.
const KernelCapabilities kDshRuntimeCapabilities = KernelCapabilities.full();

/// DSH runtime identity and version metadata helpers.
class DshRuntimeDescriptor {
  const DshRuntimeDescriptor._();

  static const KernelRuntimeDescriptor descriptor = kDshRuntimeDescriptor;
  static const KernelCapabilities capabilities = kDshRuntimeCapabilities;

  /// Canonical npm package scope for DSH core.
  static const String packageName = '@deepseek-ai/dsh';

  /// Canonical companion bridge package name.
  static const String bridgePackageName = 'dsh-gbridge';
}
