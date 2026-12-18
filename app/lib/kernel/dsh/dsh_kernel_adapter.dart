import '../agent_kernel_port.dart';
import '../kernel_models.dart';
import 'dsh_auth_policy.dart';
import 'dsh_provider_codec.dart';
import 'dsh_runtime_descriptor.dart';
import 'dsh_schema_normalizer.dart';

/// Concrete [AgentKernelPort] adapter for DeepSeek Harness (`@deepseek-ai/dsh`).
///
/// Concentrates every DSH/Cordis/Schemastery protocol rule, capability flag,
/// auth policy, provider codec, and schema normalizer behind the kernel-agnostic
/// port contract.
class DshKernelAdapter implements AgentKernelPort {
  const DshKernelAdapter({
    KernelRuntimeDescriptor descriptor = kDshRuntimeDescriptor,
    KernelCapabilities capabilities = kDshRuntimeCapabilities,
    KernelAuthPolicy authPolicy = DshAuthPolicy.instance,
    SchemaNormalizerPort schemaNormalizer = DshSchemaNormalizer.instance,
    ProviderCodecPort providerCodec = DshProviderCodec.instance,
  })  : _descriptor = descriptor,
        _capabilities = capabilities,
        _authPolicy = authPolicy,
        _schemaNormalizer = schemaNormalizer,
        _providerCodec = providerCodec;

  static const DshKernelAdapter instance = DshKernelAdapter();

  static const String wireKindToolApproval = 'tool_approval';
  static const String wireKindUserQuestions = 'user_questions';
  static const String wireKindCordisRun = 'cordis_run';

  final KernelRuntimeDescriptor _descriptor;
  final KernelCapabilities _capabilities;
  final KernelAuthPolicy _authPolicy;
  final SchemaNormalizerPort _schemaNormalizer;
  final ProviderCodecPort _providerCodec;

  @override
  KernelRuntimeDescriptor get descriptor => _descriptor;

  @override
  KernelCapabilities get capabilities => _capabilities;

  @override
  KernelAuthPolicy get authPolicy => _authPolicy;

  @override
  SchemaNormalizerPort get schemaNormalizer => _schemaNormalizer;

  @override
  ProviderCodecPort get providerCodec => _providerCodec;

  @override
  InteractionKind classifyInteractionKind(String wireKind) {
    switch (wireKind.trim()) {
      case wireKindCordisRun:
        return InteractionKind.runtimeModuleApproval;
      case wireKindUserQuestions:
        return InteractionKind.userQuestions;
      case wireKindToolApproval:
      case 'permission':
      case 'approval':
        return InteractionKind.toolApproval;
      default:
        return InteractionKind.unknown;
    }
  }

  @override
  String wireKindForInteraction(InteractionKind kind) => switch (kind) {
        InteractionKind.runtimeModuleApproval => wireKindCordisRun,
        InteractionKind.userQuestions => wireKindUserQuestions,
        InteractionKind.toolApproval => wireKindToolApproval,
        InteractionKind.unknown => 'unknown',
      };

  @override
  RuntimeModuleApproval? decodeRuntimeModuleApproval({
    required String interactionId,
    required String wireKind,
    required Map<String, dynamic> payload,
    String? sessionId,
    String? subagentLabel,
  }) {
    if (classifyInteractionKind(wireKind) !=
        InteractionKind.runtimeModuleApproval) {
      return null;
    }
    return RuntimeModuleApproval(
      interactionId: interactionId,
      moduleName: (payload['pluginName'] ?? payload['name'] ?? 'dynamic-plugin')
          .toString(),
      summary: (payload['summary'] ?? payload['reason'] ?? '请求加载动态 Cordis 模块')
          .toString(),
      codePreview: (payload['code'] ?? payload['source'] ?? '').toString(),
      sessionId: sessionId ?? payload['sessionId']?.toString(),
      subagentLabel: subagentLabel,
    );
  }

  @override
  String formatSavingLabel({
    required bool saving,
    required bool dirty,
    required String submitLabel,
  }) {
    if (saving) return '正在写入 ${descriptor.effectiveShortName}…';
    return dirty ? '$submitLabel（有未保存改动）' : submitLabel;
  }

  @override
  String formatSaveErrorTitle() =>
      '写入 ${descriptor.effectiveShortName} 配置失败（修改已保留）';

  @override
  String formatDeleteEntryMessage() =>
      '移除该配置条目后，点击底部保存按钮将同步写入当前 ${descriptor.effectiveShortName} 主机。';
}
