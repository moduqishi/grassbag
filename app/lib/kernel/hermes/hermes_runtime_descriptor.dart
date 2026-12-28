import '../kernel_models.dart';

/// Canonical runtime descriptor for remote `NousResearch/hermes-agent`
/// Gateway Webapp Listeners (port 9120 by default).
///
/// PERMANENT INVARIANT: `supportsLocalContainer` MUST ALWAYS remain `false`.
/// GrassBag supports Hermes strictly as a remote client.
const KernelRuntimeDescriptor kHermesRuntimeDescriptor = KernelRuntimeDescriptor(
  kernelId: 'hermes',
  displayName: 'Hermes',
  shortName: 'Hermes',
  versionSpec: 'hermes-agent',
  defaultCoreVersion: '0.24.0',
  configPathHint: '~/.hermes/config.yaml',
  installGuide: 'hermes gateway run',
  defaultPort: 9120,
  supportsLocalContainer: false,
  bridgePackageName: '',
  lanTokenPathHint: '~/.hermes/.env (HERMES_DASHBOARD_SESSION_TOKEN)',
  presetPatchYamlPlaceholder:
      'model:\n  default: nous/hermes-4\n  reasoning_effort: medium\n',
  accountDisplayName: 'Nous Research',
  accountBadgeLabel: 'HM',
  desktopAppDisplayName: 'Hermes',
  cliBinaryName: 'hermes',
  desktopProfilePathHint: '~/.hermes/profiles/default',
);

/// Full capability matrix illuminated by a remote Hermes Gateway Webapp Listener.
///
/// Strictly disables `localContainer` and DSH-only Mini-App/Cordis flags while
/// illuminating dual-mode authentication, memory, skills, messaging gateway,
/// runtime profiles, `.env` secrets, git review, host terminal, realtime voice,
/// bot screen, usage insights, and group chats.
const KernelCapabilities kHermesRuntimeCapabilities = KernelCapabilities(
  workspaceSearch: true,
  streamingFollow: true,
  turnQueueSteer: true,
  subagentStreams: true,
  dynamicModules: false,
  schemaSettings: true,
  localContainer: false,
  mcpServers: true,
  scheduledTasks: true,
  sessionGoals: true,
  encryptedCredentialVault: true,
  sduiExtensions: false,
  miniAppRpcTools: false,
  miniAppHotPreview: false,
  miniAppOfflineValidator: false,
  miniAppSkillAutoSeed: false,
  memoryManagement: true,
  skillsManagement: true,
  messagingGateway: true,
  runtimeProfiles: true,
  envSecretsManagement: true,
  gitReviewWorkbench: true,
  hostTerminal: true,
  voiceRealtime: true,
  botScreen: true,
  globalUsageInsights: true,
  passwordAuth: true,
  browserPkceAuth: true,
  portalCloudAuth: true,
  groupChats: true,
);

/// Hermes remote runtime metadata and localized display helpers.
class HermesRuntimeDescriptor {
  const HermesRuntimeDescriptor._();

  static const KernelRuntimeDescriptor descriptor = kHermesRuntimeDescriptor;
  static const KernelCapabilities capabilities = kHermesRuntimeCapabilities;

  static const String kernelId = 'hermes';
  static const int defaultPort = 9120;

  /// Human-readable Chinese label for a persisted Hermes authentication mode.
  static String formatAuthModeLabel(String? authMode) {
    switch ((authMode ?? '').trim().toLowerCase()) {
      case 'password':
        return '账号密码（Native PKCE）';
      case 'browser':
        return '浏览器 OAuth / OIDC';
      case 'token':
        return 'Deployment Session Token';
      case 'portal':
        return 'Nous Portal 云端实例';
      case 'cookie':
        return '网页会话 Cookie';
      case 'none':
        return '免认证（本地 / 内网）';
      default:
        return '自动协商';
    }
  }

  /// Concise Chinese setup guide shown in remote host connection help.
  static const String remoteSetupGuide = '''
1. 在远端服务器启用 Webapp Listener（默认端口 9120）：
   hermes gateway run
   或后台常驻：hermes gateway install && hermes gateway start
2. 推荐配置至少一种认证方式：
   • 账号密码：执行 hermes webapp password
   • 浏览器 SSO：配置 Nous OAuth / Self-Hosted OIDC
   • 静态令牌：设置环境变量 HERMES_DASHBOARD_SESSION_TOKEN
3. 若经 Tailscale Serve / Cloudflare Tunnel / Nginx 反代暴露，请在 ~/.hermes/config.yaml 中配置 webapp.public_url 与 dashboard.trusted_proxies。''';
}
