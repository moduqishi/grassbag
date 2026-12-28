import '../agent_kernel_port.dart';

/// Bundle visibility policy for remote Hermes Gateways.
///
/// Hermes uses native plugins/skills rather than `@deepseek-ai/dsh-*` bundles
/// or companion bridge helpers.
class HermesBundlePolicy implements KernelBundlePolicy {
  const HermesBundlePolicy();

  static const HermesBundlePolicy instance = HermesBundlePolicy();

  static const Set<String> _hiddenCoreBundles = <String>{};

  @override
  Set<String> get hiddenCoreBundles => _hiddenCoreBundles;

  @override
  bool isHiddenCoreBundle(String bundleId) => false;

  @override
  bool isOfficialBundle(String bundleId) {
    final clean = bundleId.trim().toLowerCase();
    return clean.startsWith('hermes-') || clean.startsWith('nous-');
  }

  @override
  String formatBundleDisplayName(String bundleId) => bundleId.trim();

  @override
  bool isBridgePlugin(String pluginId) => false;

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
