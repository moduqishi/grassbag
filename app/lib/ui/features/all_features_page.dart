import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/native_bridge.dart';
import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_ios27_primitives.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/ui_adapter.dart';
import '../common/grassbag_sheets.dart';
import '../common/pending_inbox_sheet.dart';
import 'gateway_center_page.dart';
import 'git_review_page.dart';
import 'jobs_page.dart';
import 'memory_center_page.dart';
import 'mini_apps_page.dart';
import 'plugins_center_page.dart';
import 'presets_manager_page.dart';
import 'profiles_and_env_page.dart';
import 'remote_screen_page.dart';
import 'schedules_page.dart';
import 'sdui_extensions_page.dart';
import 'skills_center_page.dart';
import 'subagents_page.dart';
import 'voice_live_sheet.dart';

class _FeatureTileSpec {
  const _FeatureTileSpec({
    required this.icon,
    required this.symbol,
    required this.color,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.badgeText,
    this.badgeColor,
    this.badgeBg,
  });

  final IconData icon;
  final String symbol;
  final Color color;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final String? badgeText;
  final Color? badgeColor;
  final Color? badgeBg;
}

class _FeatureSectionSpec {
  const _FeatureSectionSpec({
    required this.title,
    required this.tiles,
  });

  final String title;
  final List<_FeatureTileSpec> tiles;
}

class AllFeaturesPage extends ConsumerWidget {
  const AllFeaturesPage({
    super.key,
    required this.onOpenTerminal,
    required this.onOpenSessionDetail,
    required this.onOpenHosts,
    required this.onOpenPlugins,
    required this.onOpenPhoneControl,
    required this.onOpenWebUi,
    this.onOpenSubagents,
    this.onOpenSchedules,
    this.onOpenJobs,
    this.onOpenSdui,
  });

  final VoidCallback onOpenTerminal;
  final VoidCallback onOpenSessionDetail;
  final VoidCallback onOpenHosts;
  final VoidCallback onOpenPlugins;
  final VoidCallback onOpenPhoneControl;
  final VoidCallback onOpenWebUi;
  final VoidCallback? onOpenSubagents;
  final VoidCallback? onOpenSchedules;
  final VoidCallback? onOpenJobs;
  final VoidCallback? onOpenSdui;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(
      appProvider.select(
        (s) => (
          glassTier: s.glassTier,
          hostsCount: s.hosts.length,
          pluginsCount: s.plugins.length,
          installedPluginsCount: s.plugins.where((p) => !p.isHiddenCoreFor(s.kernel) && p.installed).length,
          presetsCount: s.presets.length,
          subagentsCount: s.subagents.length,
          schedulesCount: s.schedules.length,
          activeScheduleCount: s.activeScheduleCount,
          jobsCount: s.jobs.length,
          runningJobsCount: s.runningJobsCount,
          sduiCount: s.sduiSurfaces.length,
          workspaceDiffsCount: s.workspaceDiffs.length,
          pendingInboxCount: s.pendingInboxCount,
          pendingMemoryCount: s.pendingMemoryCount,
          cronInboxUnreadCount: s.cronInboxUnreadCount,
          pendingPairingCount: s.pendingPairingCount,
          kernelCaps: s.kernel.capabilities,
          liveCapabilities: s.liveCapabilities,
          connectionPhase: s.connectionPhase,
          activeHost: s.activeHost,
          hasLocalUpdates: s.localHost.hasLocalUpdates,
          nativePermissions: s.nativePermissions,
        ),
      ),
    );
    final state = ref.read(appProvider);
    final t = GrassBagTokens.of(context);
    final isWide = MediaQuery.sizeOf(context).width >= 760;
    final navigator = Navigator.of(context);
    final hostNeedsAttention = state.connectionPhase != ConnectionPhase.connected ||
        state.activeHost.needsAuth;
    final hostHasUpdate = !hostNeedsAttention &&
        state.activeHost.isLocal &&
        state.localHost.hasLocalUpdates;
    final phoneReady = state.nativePermissions.accessibilityEnabled &&
        !state.nativePermissions.accessibilityNeedsRetoggle;
    final ctrl = ref.read(appProvider.notifier);
    final caps = state.liveCapabilities;
    final isConnected = state.connectionPhase == ConnectionPhase.connected;
    bool domainSupported(String domain) {
      if (!isConnected) return true; // Let user inspect cached/guidance state while offline.
      if (caps == null) return true;
      return caps.hasDomain(domain);
    }

    final pluginsSupported = domainSupported('plugins');
    final scheduleSupported = domainSupported('schedule');
    final jobsSupported = domainSupported('jobs');
    final subagentsSupported = domainSupported('subagents');
    final sduiSupported = domainSupported('sdui');
    final directSdui = state.activeHost.directMode ||
        caps?.bridgeVersion == 'direct' ||
        caps?.domains['sdui']?.reason == 'direct_mode';

    void notifyUnsupported(String featureName, String domain) {
      final isDirect = state.activeHost.directMode || caps?.bridgeVersion == 'direct';
      final reason = caps?.domains[domain]?.reason ?? '';
      final bridgePkg = state.kernel.descriptor.bridgePackageName.trim();
      final bridgeSuffix = bridgePkg.isNotEmpty ? '（$bridgePkg）' : '';
      final hint = (isDirect || reason == 'direct_mode')
          ? '「$featureName」需要远程主机安装连接助手插件$bridgeSuffix后启用'
          : '当前主机未开放「$featureName」接口（$domain 不可用）';
      ctrl.showToast(hint, tone: ToastTone.info);
    }

    final sz = MediaQuery.sizeOf(context);
    final isTabletLayout =
        (sz.width >= 840 && sz.height >= 480) || (sz.width >= 680 && sz.height >= 640);

    void pushOrCall(VoidCallback? cb, WidgetBuilder builder) {
      if (cb != null) {
        cb();
      } else {
        navigator.push(GrassBagPageRoute<void>(builder: builder));
      }
    }

    final kCaps = state.kernel.capabilities;
    final showMemoryCenter = kCaps.memoryManagement;
    final showSkillsCenter = kCaps.skillsManagement;
    final showProfilesAndCompute = kCaps.runtimeProfiles ||
        kCaps.envSecretsManagement ||
        kCaps.globalUsageInsights;
    final showGatewayCenter = kCaps.messagingGateway || kCaps.groupChats;
    final showVoiceRealtime = kCaps.voiceRealtime;
    final showRemoteScreen = kCaps.botScreen;
    final showGitReview = kCaps.gitReviewWorkbench;
    final showAdvancedHubsSection = showMemoryCenter ||
        showSkillsCenter ||
        showProfilesAndCompute ||
        showGatewayCenter ||
        showVoiceRealtime ||
        showRemoteScreen ||
        showGitReview;

    final sections = <_FeatureSectionSpec>[
      if (showAdvancedHubsSection)
        _FeatureSectionSpec(
          title: '智能能力中心',
          tiles: [
            if (showMemoryCenter)
              _FeatureTileSpec(
                icon: CupertinoIcons.book_fill,
                symbol: 'brain.head.profile',
                color: t.isDark
                    ? const Color(0xFF60A5FA)
                    : const Color(0xFF2563EB),
                title: '记忆中心',
                subtitle: '核心记忆与待审',
                badgeText: state.pendingMemoryCount > 0
                    ? '${state.pendingMemoryCount} 待审'
                    : null,
                badgeColor: t.warn,
                badgeBg: t.warnSoft,
                onTap: () => pushOrCall(
                  null,
                  (_) => const MemoryCenterPage(),
                ),
              ),
            if (showSkillsCenter)
              _FeatureTileSpec(
                icon: CupertinoIcons.wand_stars,
                symbol: 'wand.and.stars',
                color: t.isDark
                    ? const Color(0xFF34D399)
                    : const Color(0xFF059669),
                title: '技能中心',
                subtitle: '技能、市场与图谱',
                onTap: () => pushOrCall(
                  null,
                  (_) => const SkillsCenterPage(),
                ),
              ),
            if (showProfilesAndCompute)
              _FeatureTileSpec(
                icon: CupertinoIcons.person_2_square_stack_fill,
                symbol: 'cpu.fill',
                color: t.isDark
                    ? const Color(0xFFA78BFA)
                    : const Color(0xFF7C3AED),
                title: '多实例与算力',
                subtitle: '实例、密钥与算力',
                badgeText: state.activeHost.activeProfile != null &&
                        state.activeHost.activeProfile!.trim().isNotEmpty
                    ? state.activeHost.activeProfile!.trim()
                    : null,
                badgeColor: t.primary,
                badgeBg: t.primarySoft,
                onTap: () => pushOrCall(
                  null,
                  (_) => const ProfilesAndEnvPage(),
                ),
              ),
            if (showGatewayCenter)
              _FeatureTileSpec(
                icon: CupertinoIcons.antenna_radiowaves_left_right,
                symbol: 'antenna.radiowaves.left.and.right',
                color: t.isDark
                    ? const Color(0xFF38BDF8)
                    : const Color(0xFF0284C7),
                title: '多渠道网关与群聊',
                subtitle: '21 平台、配对与群聊',
                badgeText: state.pendingPairingCount > 0
                    ? '${state.pendingPairingCount} 配对'
                    : null,
                badgeColor: t.warn,
                badgeBg: t.warnSoft,
                onTap: () => pushOrCall(
                  null,
                  (_) => const GatewayCenterPage(),
                ),
              ),
            if (showVoiceRealtime)
              _FeatureTileSpec(
                icon: CupertinoIcons.waveform_circle_fill,
                symbol: 'waveform.circle.fill',
                color: t.isDark
                    ? const Color(0xFFF472B6)
                    : const Color(0xFFDB2777),
                title: '实时语音对话',
                subtitle: '4 引擎声控与唤醒词',
                onTap: () => pushOrCall(
                  null,
                  (_) => const VoiceLivePage(),
                ),
              ),
            if (showRemoteScreen)
              _FeatureTileSpec(
                icon: CupertinoIcons.desktopcomputer,
                symbol: 'macwindow',
                color: t.isDark
                    ? const Color(0xFFFBBF24)
                    : const Color(0xFFD97706),
                title: '远程虚拟屏幕',
                subtitle: '桌面观察与人工接管',
                onTap: () => pushOrCall(
                  null,
                  (_) => const RemoteScreenPage(),
                ),
              ),
            if (showGitReview)
              _FeatureTileSpec(
                icon: CupertinoIcons.arrow_merge,
                symbol: 'arrow.triangle.pull',
                color: t.isDark
                    ? const Color(0xFF4ADE80)
                    : const Color(0xFF16A34A),
                title: 'Git 审阅与 PR',
                subtitle: 'Diff、暂存与提交发布',
                onTap: () => pushOrCall(
                  null,
                  (_) => GitReviewPage(
                    initialCwd: state.activeWorkspaceItem?.path,
                  ),
                ),
              ),
          ],
        ),
      _FeatureSectionSpec(
        title: '工作台与会话',
        tiles: [
          _FeatureTileSpec(
            icon: CupertinoIcons.tray_fill,
            symbol: 'tray.fill',
            color: state.pendingInboxCount > 0 ? t.warn : t.primary,
            title: '待处理收件箱',
            subtitle: '审批、提问与重试',
            badgeText: state.pendingInboxCount > 0
                ? '${state.pendingInboxCount} 项'
                : null,
            badgeColor: t.warn,
            badgeBg: t.warnSoft,
            onTap: () {
              showPendingInboxSheet(
                context,
                ref,
                onOpenJobs: () => pushOrCall(onOpenJobs, (_) => const JobsPage()),
                onOpenHosts: onOpenHosts,
                onNavigateToChat: () {
                  if (navigator.canPop()) navigator.pop();
                },
              );
            },
          ),
          _FeatureTileSpec(
            icon: CupertinoIcons.folder_fill,
            symbol: 'folder.fill',
            color: t.primary,
            title: '对话详情',
            subtitle: '文件、进度与用量',
            badgeText: state.workspaceDiffs.isNotEmpty
                ? '${state.workspaceDiffs.length} 改动'
                : null,
            badgeColor: t.primary,
            badgeBg: t.primarySoft,
            onTap: () {
              if (isTabletLayout && navigator.canPop()) {
                navigator.pop();
              }
              onOpenSessionDetail();
            },
          ),
          _FeatureTileSpec(
            icon: CupertinoIcons.chevron_left_slash_chevron_right,
            symbol: 'terminal.fill',
            color: t.isDark ? const Color(0xFF94A3B8) : const Color(0xFF3E5368),
            title: '终端',
            subtitle: '本机与远程命令行',
            onTap: onOpenTerminal,
          ),
          _FeatureTileSpec(
            icon: CupertinoIcons.arrow_branch,
            symbol: 'arrow.triangle.branch',
            color: t.dusk,
            title: '协作子代理',
            subtitle: subagentsSupported ? '分派任务，补充指令' : '主机未启用子代理',
            badgeText: !subagentsSupported
                ? '不可用'
                : (state.subagents.isNotEmpty ? '${state.subagents.length} 条' : null),
            badgeColor: !subagentsSupported ? t.text3 : t.dusk,
            badgeBg: !subagentsSupported
                ? t.fill1
                : t.dusk.withValues(alpha: t.isDark ? 0.22 : 0.12),
            onTap: subagentsSupported
                ? () => pushOrCall(onOpenSubagents, (_) => const SubagentsPage())
                : () => notifyUnsupported('协作子代理', 'subagents'),
          ),
          _FeatureTileSpec(
            icon: CupertinoIcons.globe,
            symbol: 'globe',
            color: t.isDark ? const Color(0xFF45B9AA) : const Color(0xFF34766F),
            title: '网页工作台',
            subtitle: '打开内核网页端',
            onTap: onOpenWebUi,
          ),
        ],
      ),
      _FeatureSectionSpec(
        title: '自动化与扩展',
        tiles: [
          _FeatureTileSpec(
            icon: CupertinoIcons.cube_box_fill,
            symbol: 'shippingbox.fill',
            color: t.primary,
            title: '小程序工坊',
            subtitle: '用 AI 创建或导入',
            onTap: () => pushOrCall(
              null,
              (_) => MiniAppsCenterPage(onOpenHostSettings: onOpenHosts),
            ),
          ),
          _FeatureTileSpec(
            icon: CupertinoIcons.square_stack_3d_up_fill,
            symbol: 'square.stack.3d.up.fill',
            color: t.ok,
            title: '插件与市场',
            subtitle: pluginsSupported ? '安装和管理插件' : '主机未开放插件管理',
            badgeText: !pluginsSupported
                ? '不可用'
                : (state.plugins.where((p) => !p.isHiddenCoreFor(state.kernel) && p.installed).isNotEmpty
                    ? '${state.plugins.where((p) => !p.isHiddenCoreFor(state.kernel) && p.installed).length} 已装'
                    : null),
            badgeColor: !pluginsSupported ? t.text3 : t.ok,
            badgeBg: !pluginsSupported ? t.fill1 : t.okSoft,
            onTap: pluginsSupported
                ? () => pushOrCall(onOpenPlugins, (_) => const PluginsCenterPage())
                : () => notifyUnsupported('插件与市场', 'plugins'),
          ),
          _FeatureTileSpec(
            icon: CupertinoIcons.sparkles,
            symbol: 'sparkles',
            color: t.isDark ? const Color(0xFFA993DE) : const Color(0xFF6B5B8E),
            title: '预设管理',
            subtitle: '切换、编辑和导入',
            badgeText: state.presets.isNotEmpty ? '${state.presets.length} 预设' : null,
            badgeColor: t.isDark ? const Color(0xFFA993DE) : const Color(0xFF6B5B8E),
            badgeBg: (t.isDark ? const Color(0xFFA993DE) : const Color(0xFF6B5B8E))
                .withValues(alpha: t.isDark ? 0.20 : 0.12),
            onTap: () => pushOrCall(null, (_) => const PresetsManagerPage()),
          ),
          _FeatureTileSpec(
            icon: CupertinoIcons.clock_fill,
            symbol: 'clock.fill',
            color: t.warn,
            title: '定时任务',
            subtitle: scheduleSupported ? '按计划自动执行' : '主机未启用定时任务',
            badgeText: !scheduleSupported
                ? '不可用'
                : (state.cronInboxUnreadCount > 0
                    ? '${state.cronInboxUnreadCount} 未读'
                    : (state.activeScheduleCount > 0
                        ? '${state.activeScheduleCount} 启用'
                        : null)),
            badgeColor: !scheduleSupported ? t.text3 : t.warn,
            badgeBg: !scheduleSupported ? t.fill1 : t.warnSoft,
            onTap: scheduleSupported
                ? () => pushOrCall(onOpenSchedules, (_) => const SchedulesPage())
                : () => notifyUnsupported('定时任务', 'schedule'),
          ),
          _FeatureTileSpec(
            icon: CupertinoIcons.waveform_path_ecg,
            symbol: 'waveform.path.ecg',
            color: t.isDark ? const Color(0xFF34D399) : const Color(0xFF0E9F6E),
            title: '后台任务',
            subtitle: jobsSupported ? '查看进度和日志' : '主机未开放后台任务',
            badgeText: !jobsSupported
                ? '不可用'
                : (state.runningJobsCount > 0
                    ? '${state.runningJobsCount} 运行中'
                    : null),
            badgeColor: !jobsSupported ? t.text3 : t.ok,
            badgeBg: !jobsSupported ? t.fill1 : t.okSoft,
            onTap: jobsSupported
                ? () => pushOrCall(onOpenJobs, (_) => const JobsPage())
                : () => notifyUnsupported('后台任务', 'jobs'),
          ),
          _FeatureTileSpec(
            icon: CupertinoIcons.chart_bar_alt_fill,
            symbol: 'chart.bar.fill',
            color: t.isDark ? const Color(0xFFF472B6) : const Color(0xFFC026D3),
            title: '诊断与扩展',
            subtitle: sduiSupported
                ? '扩展面板与诊断'
                : (directSdui ? '直连不支持扩展面板' : '主机未启用扩展面板'),
            badgeText: !sduiSupported
                ? (directSdui ? '需装助手' : '不可用')
                : (state.sduiSurfaces.isNotEmpty ? '${state.sduiSurfaces.length} 面板' : null),
            badgeColor: !sduiSupported
                ? t.warn
                : (t.isDark ? const Color(0xFFF472B6) : const Color(0xFFC026D3)),
            badgeBg: !sduiSupported
                ? t.warnSoft
                : (t.isDark ? const Color(0xFFF472B6) : const Color(0xFFC026D3))
                    .withValues(alpha: t.isDark ? 0.20 : 0.11),
            onTap: sduiSupported
                ? () => pushOrCall(onOpenSdui, (_) => const SduiExtensionsPage())
                : () => notifyUnsupported('诊断与扩展', 'sdui'),
          ),
        ],
      ),
      _FeatureSectionSpec(
        title: '设备与系统',
        tiles: [
          _FeatureTileSpec(
            icon: CupertinoIcons.tray_2_fill,
            symbol: 'desktopcomputer',
            color: t.isDark ? const Color(0xFF818CF8) : const Color(0xFF4B67B4),
            title: '主机与环境',
            subtitle: state.activeHost.needsAuth
                ? '连接远程设备'
                : (state.connectionPhase != ConnectionPhase.connected
                    ? '检查主机连接'
                    : '管理本机和远程设备'),
            badgeText: state.activeHost.needsAuth
                ? '待授权'
                : (hostNeedsAttention
                    ? '未连接'
                    : (hostHasUpdate ? '可更新' : '已连通')),
            badgeColor: hostNeedsAttention
                ? t.warn
                : (hostHasUpdate ? t.primary : t.ok),
            badgeBg: hostNeedsAttention
                ? t.warnSoft
                : (hostHasUpdate ? t.primarySoft : t.okSoft),
            onTap: onOpenHosts,
          ),
          if (GrassBagNativeBridge.instance.isAndroidNative)
            _FeatureTileSpec(
              icon: CupertinoIcons.device_phone_portrait,
              symbol: 'iphone',
              color: t.isDark ? const Color(0xFF4DA3E8) : const Color(0xFF2B7FC3),
              title: '操控手机',
              subtitle: '无障碍与安全护栏',
              badgeText: phoneReady ? '已就绪' : '待开启',
              badgeColor: phoneReady ? t.ok : t.warn,
              badgeBg: phoneReady ? t.okSoft : t.warnSoft,
              onTap: onOpenPhoneControl,
            ),
        ],
      ),
    ];

    final metrics = GbViewportMetrics.of(context);
    final topPad = metrics.effectiveTopInset;
    final botPad = metrics.bottomSafeInset;
    final textScaleFactor =
        MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 1.6);
    final columns = isWide ? 4 : 2;
    final tileWidth = ((isWide ? 780.0 : sz.width) - 32 - 10 * (columns - 1)) / columns;
    // Reserve a second title line only if the six-character heading needs it.
    final wrapTitle = tileWidth - 24 < 6 * 14.5 * textScaleFactor;
    final cardExtent = 72 + (wrapTitle ? 80.0 : 60.0) * textScaleFactor;

    // Both renderers use the exact same filtered features, live badges,
    // connection checks and navigation closures. Never dispatch a command
    // or a route name supplied by the platform.
    final nativeBar = GbPageScope.nativeChrome(context);
    void goBack() => Navigator.of(context).maybePop();
    Widget renderFeatures(Widget legacy) {
      Widget fallback() => !nativeBar
          ? legacy
          : Stack(children: [
              Positioned.fill(child: legacy),
              Positioned(
                top: 0, left: 0, right: 0,
                child: GrassBagUnifiedHeader(
                  title: '全部功能', tier: state.glassTier, onBack: goBack,
                ),
              ),
            ]);
      if (GbPageScope.of(context) == null) return legacy;
      final children = <GbElementNode>[];
      for (final (index, group) in sections.indexed) {
        children.add(GbElementNode(
          id: GbNodeId('features:heading:$index'),
          kind: GbElement.text,
          props: {'title': group.title, 'font': 'subheadline', 'groupTitle': true},
        ));
        children.add(GbElementNode(
          id: GbNodeId('features:grid:$index'),
          kind: GbElement.grid,
          props: {'columns': columns, 'spacing': 10},
          children: [
            for (final tile in group.tiles)
              GbElementNode(
                id: GbNodeId('features:${tile.symbol}'),
                kind: GbElement.item,
                props: {
                  'tile': true,
                  'icon': tile.symbol,
                  'title': tile.title,
                  'subtitle': tile.subtitle,
                  if (tile.badgeText != null) 'badge': tile.badgeText!,
                  'iconTint': tile.color.toARGB32(),
                  if (tile.badgeColor != null) 'badgeTint': tile.badgeColor!.toARGB32(),
                  if (tile.badgeBg != null) 'badgeFill': tile.badgeBg!.toARGB32(),
                  if (tile.badgeText != null && tile.badgeColor == t.warn) 'warn': true,
                },
                handlers: {GbInput.press: (_) => tile.onTap()},
              ),
          ],
        ));
      }
      try {
        return GbSurfaceHost(
          owner: context,
          tree: GbSurfaceTree(GbElementNode(
            id: const GbNodeId('features'),
            kind: GbElement.page,
            props: {
              if (nativeBar) ...{'nativeBack': true, 'barTitle': '全部功能', 'barTop': topPad + 12},
            },
            handlers: {if (nativeBar) GbInput.press: (_) => goBack()},
            children: children,
          )),
          padding: EdgeInsets.fromLTRB(16, topPad + 76, 16, botPad + 28),
          fallback: (_) => fallback(),
        );
      } on FormatException {
        return fallback();
      }
    }

    final ambientTier = resolveAmbientGlassTier(context);
    final effectiveTier = resolveEffectiveGlassTier(context, state.glassTier);
    final resolvedGlassTier = effectiveTier.index > ambientTier.index
        ? effectiveTier
        : ambientTier;

    return GrassBagGlassTierScope(
      tier: resolvedGlassTier,
      child: GrassBagGlassPage(
        child: Scaffold(
        backgroundColor: Colors.transparent,
        body: GrassBagScrollProgressHost(
          builder: (context, scrollProgress) => Stack(
            children: [
              Positioned.fill(
                child: Center(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: isWide ? 780 : double.infinity),
                    child: renderFeatures(CustomScrollView(
                      physics: const BouncingScrollPhysics(
                        parent: AlwaysScrollableScrollPhysics(),
                      ),
                      slivers: [
                        SliverPadding(padding: EdgeInsets.only(top: topPad + 76)),
                        for (var si = 0; si < sections.length; si++) ...[
                          SliverPadding(
                            padding: EdgeInsets.fromLTRB(26, si == 0 ? 4 : 20, 26, 8),
                            sliver: SliverToBoxAdapter(
                              child: Text(
                                sections[si].title,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                  letterSpacing: 0.1,
                                  color: t.text3,
                                ),
                              ),
                            ),
                          ),
                          ..._buildBalancedSectionSlivers(
                            tiles: sections[si].tiles,
                            columns: columns,
                            cardExtent: cardExtent,
                          ),
                        ],
                        SliverPadding(padding: EdgeInsets.only(bottom: botPad + 28)),
                      ],
                    )),
                  ),
                ),
              ),
              if (!nativeBar)
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  child: GrassBagUnifiedHeader(
                    title: '全部功能',
                    tier: state.glassTier,
                    scrollProgressListenable: scrollProgress,
                    onBack: goBack,
                  ),
                ),
              const GrassBagToastOverlay(bottomOffset: 28),
            ],
          ),
        ),
      ),
      ),
    );
  }
  List<Widget> _buildBalancedSectionSlivers({
    required List<_FeatureTileSpec> tiles,
    required int columns,
    required double cardExtent,
  }) {
    if (tiles.isEmpty) return const [];
    // When a 2-column section has an odd tile count, promote the single
    // trailing tile into a balanced full-width quick-action glass strip so
    // the grid never leaves an unbalanced empty half-row void.
    final promoteTrailing = columns == 2 && tiles.length.isOdd;
    final gridCount = promoteTrailing ? tiles.length - 1 : tiles.length;
    return [
      if (gridCount > 0)
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          sliver: SliverGrid(
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: columns,
              mainAxisSpacing: 11,
              crossAxisSpacing: 11,
              mainAxisExtent: cardExtent,
            ),
            delegate: SliverChildBuilderDelegate(
              (_, i) => _FeatureGridCard(spec: tiles[i]),
              childCount: gridCount,
            ),
          ),
        ),
      if (promoteTrailing)
        SliverPadding(
          padding: EdgeInsets.fromLTRB(16, gridCount > 0 ? 11 : 0, 16, 0),
          sliver: SliverToBoxAdapter(
            child: _FeatureFullWidthTile(
              key: ValueKey('feature-full-tile:${tiles.last.symbol}'),
              spec: tiles.last,
            ),
          ),
        ),
    ];
  }
}

class _FeatureGridCard extends StatelessWidget {
  const _FeatureGridCard({required this.spec});

  final _FeatureTileSpec spec;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.6,
      child: GrassBagSpringTap(
        pressedScale: 0.965,
        borderRadius: 24,
        haptic: true,
        onTap: spec.onTap,
        child: _FeatureNeutralGlassCard(
          borderRadius: 24,
          accent: spec.color,
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  GrassBagFrostedIconBadge(
                    icon: spec.icon,
                    accent: spec.color,
                    size: 40,
                    borderRadius: 12.5,
                    iconSize: 19,
                  ),
                  if (spec.badgeText != null && spec.badgeText!.isNotEmpty) ...[
                    const SizedBox(width: 6),
                    Flexible(
                      child: _FeatureStatusPill(
                        label: spec.badgeText!,
                        accent: spec.badgeColor,
                        background: spec.badgeBg,
                      ),
                    ),
                  ],
                ],
              ),
              // Anchor titles to the icon, not to the number of caption lines.
              SizedBox(height: MediaQuery.textScalerOf(context).scale(11).clamp(11.0, 15.0)),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    spec.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 15,
                      height: 1.28,
                      fontWeight: FontWeight.w600,
                      letterSpacing: -0.25,
                      color: t.text,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    spec.subtitle,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, height: 1.3, color: t.text3),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Balanced full-width Apple Control-Center quick-action glass strip used when
/// a 2-column section has an odd trailing tile (zero orphan half-row voids).
class _FeatureFullWidthTile extends StatelessWidget {
  const _FeatureFullWidthTile({super.key, required this.spec});

  final _FeatureTileSpec spec;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.6,
      child: GrassBagSpringTap(
        pressedScale: 0.98,
        borderRadius: 22,
        haptic: true,
        onTap: spec.onTap,
        child: _FeatureNeutralGlassCard(
          borderRadius: 22,
          accent: spec.color,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
          child: Row(
            children: [
              GrassBagFrostedIconBadge(
                icon: spec.icon,
                accent: spec.color,
                size: 40,
                borderRadius: 12.5,
                iconSize: 19,
              ),
              const SizedBox(width: 13),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      spec.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15,
                        height: 1.25,
                        fontWeight: FontWeight.w600,
                        letterSpacing: -0.25,
                        color: t.text,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      spec.subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, height: 1.28, color: t.text3),
                    ),
                  ],
                ),
              ),
              if (spec.badgeText != null && spec.badgeText!.isNotEmpty) ...[
                const SizedBox(width: 8),
                _FeatureStatusPill(
                  label: spec.badgeText!,
                  accent: spec.badgeColor,
                  background: spec.badgeBg,
                ),
              ],
              const SizedBox(width: 6),
              Icon(
                CupertinoIcons.chevron_right,
                size: 14,
                color: t.text3.withValues(alpha: 0.72),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Calm, airy Apple Control-Center / iOS 27 translucent Liquid Glass surface.
/// Uses native [GrassBagFresnelGlassSurface] (`elevated: false`,
/// `paintTopSheen: false`) with three-tier translucency (`liquid` / `frosted` /
/// `solid`), high-contrast outline restoration, and zero diagonal glossy
/// gradients, heavy drop shadows, or nested inner glass layers.
class _FeatureNeutralGlassCard extends StatelessWidget {
  const _FeatureNeutralGlassCard({
    required this.child,
    this.borderRadius = 24.0,
    this.accent,
    this.padding,
  });

  final Widget child;
  final double borderRadius;
  final Color? accent;
  final EdgeInsetsGeometry? padding;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final isLiquid = ambientTier == GrassBagGlassTier.liquid;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final fill = isSolid
        ? t.cardSolid
        : (t.isDark
            ? Color.lerp(t.cardSolid, Colors.white, isLiquid ? 0.06 : 0.05)!
                .withValues(alpha: isLiquid ? 0.48 : 0.68)
            : Colors.white.withValues(alpha: isLiquid ? 0.68 : 0.84));

    if (highContrast) {
      return DecoratedBox(
        decoration: ShapeDecoration(
          color: fill,
          shape: RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(borderRadius),
            side: BorderSide(color: t.sepStrong, width: 1.0),
          ),
        ),
        child: padding != null ? Padding(padding: padding!, child: child) : child,
      );
    }

    return GrassBagFresnelGlassSurface(
      borderRadius: borderRadius,
      padding: padding,
      elevated: false,
      paintTopSheen: false,
      tintColor: fill,
      clipBehavior: Clip.antiAlias,
      child: child,
    );
  }
}

/// Flat-translucent status pill inside feature cards — borderless in
/// `liquid` / `frosted` tiers (eliminating nested hard rings inside cards) and
/// restoring crisp outlines in `solid` and `highContrast` modes.
class _FeatureStatusPill extends StatelessWidget {
  const _FeatureStatusPill({
    required this.label,
    this.accent,
    this.background,
  });

  final String label;
  final Color? accent;
  final Color? background;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final isLiquid = ambientTier == GrassBagGlassTier.liquid;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final isNeutral = accent == null || accent == t.text3;
    final fg = isNeutral
        ? (highContrast ? t.text2 : t.text3)
        : (t.isDark ? Color.lerp(accent!, Colors.white, 0.22)! : accent!);
    final tintSource = background ?? accent;
    final bg = isNeutral
        ? (t.isDark
            ? Colors.white.withValues(alpha: isSolid ? 0.14 : (isLiquid ? 0.065 : 0.10))
            : const Color(0xFF0E1E32)
                .withValues(alpha: isSolid ? 0.10 : (isLiquid ? 0.05 : 0.075)))
        : tintSource!.withValues(
            alpha: t.isDark
                ? (isSolid ? 0.26 : (isLiquid ? 0.15 : 0.205))
                : (isSolid ? 0.18 : (isLiquid ? 0.095 : 0.135)),
          );
    final side = highContrast
        ? BorderSide(color: t.sepStrong, width: 1.0)
        : (isSolid
            ? BorderSide(
                color: isNeutral
                    ? t.sep
                    : accent!.withValues(alpha: t.isDark ? 0.34 : 0.24),
                width: 0.65,
              )
            : BorderSide.none);

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
      decoration: ShapeDecoration(
        color: bg,
        shape: StadiumBorder(side: side),
      ),
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 10.5,
          fontWeight: FontWeight.w600,
          letterSpacing: -0.1,
          fontFeatures: const [FontFeature.tabularFigures()],
          color: fg,
        ),
      ),
    );
  }
}
