import '../agent_kernel_port.dart';
import '../kernel_models.dart';

/// Concrete [MiniAppKernelBridgePolicy] for DeepSeek Harness (`@deepseek-ai/dsh`).
///
/// Advertises dual-stack `miniapp:v3` (preferred) and `miniapp:v2` (legacy
/// fallback) protocol negotiation while formatting all user-facing messages
/// strictly from [KernelRuntimeDescriptor.effectiveShortName].
class DshMiniAppBridgePolicy implements MiniAppKernelBridgePolicy {
  const DshMiniAppBridgePolicy();

  static const DshMiniAppBridgePolicy instance = DshMiniAppBridgePolicy();

  static const String protocolV3 = 'miniapp:v3';
  static const String protocolV2 = 'miniapp:v2';

  static const List<String> _protocols = [protocolV3, protocolV2];

  @override
  List<String> get preferredRpcProtocols => _protocols;

  @override
  String get primaryRpcProtocol => protocolV3;

  @override
  bool supportsProtocol(String protocol) {
    final normalized = protocol.trim();
    if (normalized.isEmpty) return false;
    return _protocols.contains(normalized);
  }

  @override
  bool isCompatibleRpcProtocol(Object? rawProtocol) {
    if (rawProtocol is int) {
      return supportsProtocol('miniapp:v$rawProtocol');
    }
    if (rawProtocol is String) {
      final trimmed = rawProtocol.trim();
      if (trimmed.isEmpty) return false;
      if (supportsProtocol(trimmed)) return true;
      final parsed = int.tryParse(trimmed);
      if (parsed != null) {
        return supportsProtocol('miniapp:v$parsed');
      }
    }
    return false;
  }

  @override
  String selectBestProtocol(Iterable<String> supportedByRemote) {
    final remote = <String>{
      for (final item in supportedByRemote)
        if (item.trim().isNotEmpty) item.trim(),
    };
    for (final candidate in _protocols) {
      if (remote.contains(candidate)) return candidate;
    }
    return protocolV2;
  }

  @override
  String formatToolsUnavailableMessage(
    KernelRuntimeDescriptor descriptor, {
    String? detail,
  }) {
    final shortName = descriptor.effectiveShortName;
    final trimmedDetail = (detail ?? '').trim();
    if (trimmedDetail.isEmpty) {
      return '当前 $shortName 小程序设备工具未就绪。设备试用需连接带插件的 $shortName，或先在本地 Studio 编辑草稿。';
    }
    final hasTerminalPunctuation = trimmedDetail.endsWith('。') ||
        trimmedDetail.endsWith('.') ||
        trimmedDetail.endsWith('！') ||
        trimmedDetail.endsWith('!');
    final separator = hasTerminalPunctuation ? '' : '。';
    return '$trimmedDetail$separator设备试用需连接带插件的 $shortName。';
  }

  @override
  String formatOfflineDraftFallbackMessage(KernelRuntimeDescriptor descriptor) {
    final shortName = descriptor.effectiveShortName;
    return '当前内核 $shortName 未启用实时设备小程序工具，已自动降级为离线草案模式，可在本地 Studio IDE 编辑或复制需求。';
  }

  @override
  bool shouldNegotiateHotPreview(KernelCapabilities capabilities) =>
      capabilities.miniAppRpcTools && capabilities.miniAppHotPreview;
}
