import '../agent_kernel_port.dart';

/// DSH concrete implementation of [KernelBundlePolicy].
///
/// Centralizes the `@deepseek-ai/dsh-*` internal host-infrastructure bundle
/// whitelist and DSH-specific built-in preset compatibility guards inside
/// `lib/kernel/dsh/`.
class DshBundlePolicy implements KernelBundlePolicy {
  const DshBundlePolicy();

  static const DshBundlePolicy instance = DshBundlePolicy();

  /// Official DSH host-infrastructure bundles hidden from Desktop DSH's Plugins manager list.
  static const Set<String> kHiddenCoreBundles = {
    '@deepseek-ai/dsh-base',
    '@deepseek-ai/dsh-web-app',
    '@deepseek-ai/dsh-headless',
    '@deepseek-ai/dsh-sdk-app',
    '@deepseek-ai/dsh-acp-app',
    '@deepseek-ai/dsh-sdk-minimal',
    '@deepseek-ai/dsh-experimental-terminal-bundle',
    '@deepseek-ai/dsh-experimental-tool-worktree',
  };

  static const String webAppBundleName = '@deepseek-ai/dsh-web-app';

  @override
  Set<String> get hiddenCoreBundles => kHiddenCoreBundles;

  @override
  bool isHiddenCoreBundle(String bundleId) =>
      kHiddenCoreBundles.contains(bundleId);

  @override
  bool isRestrictedBuiltInChatPreset({
    required String kernelVersion,
    required String presetId,
    required String presetSource,
    required String? bundleName,
    required bool managedByApp,
    required bool enabled,
    required bool isBroken,
  }) {
    return kernelVersion == '0.3.0-rc.3' &&
        presetId == 'chat' &&
        presetSource == 'builtin' &&
        bundleName == webAppBundleName &&
        !managedByApp &&
        enabled &&
        !isBroken;
  }
}
