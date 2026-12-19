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

  static const String officialScopePrefix = '@deepseek-ai/';
  static const String bridgePluginId = 'dsh-gbridge';
  static const String webAppBundleName = '@deepseek-ai/dsh-web-app';

  @override
  Set<String> get hiddenCoreBundles => kHiddenCoreBundles;

  @override
  bool isHiddenCoreBundle(String bundleId) =>
      kHiddenCoreBundles.contains(bundleId);

  @override
  bool isOfficialBundle(String bundleId) =>
      bundleId.trim().startsWith(officialScopePrefix);

  @override
  String formatBundleDisplayName(String bundleId) =>
      bundleId.startsWith(officialScopePrefix)
          ? bundleId.substring(officialScopePrefix.length)
          : bundleId;

  @override
  bool isBridgePlugin(String pluginId) {
    final id = pluginId.trim().toLowerCase();
    if (id.isEmpty) return false;
    return id == bridgePluginId || id.endsWith('/$bridgePluginId');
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
