import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

import '../../services/app_update_service.dart' show LocalBridgeReleaseCheck;
import '../../services/diagnostics_report.dart';
import '../../services/native_bridge.dart';
import '../../state/app_state.dart';
import '../../theme/android_glass_tuning.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_ios27_primitives.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/ui_adapter.dart';
import '../common/grassbag_page_transitions.dart';
import '../common/grassbag_sheets.dart';
import '../common/remote_host_connect_card.dart';
import '../features/host_capability_details.dart';
import '../features/sdui_extensions_page.dart';
import '../web/deepseek_signin_page.dart';
import '../web/official_web_page.dart';
import '../web/remote_web_login_page.dart';
import '../web/web_embed.dart';
import 'app_update_sheet.dart';
import 'dsh_dynamic_sections.dart';
import 'dsh_settings_sheets.dart';
import 'local_runtime_progress.dart';
import 'model_config_view.dart';
import 'permissions_center_page.dart';
import 'phone_control_view.dart';

enum SettingsSection {
  account('账号与余额', 'account'),
  general('通用与对话', 'general'),
  model('模型与渠道', 'models'),
  webSearch('联网搜索与抓取', 'web-search'),
  agentRuntime('智能体与终端', 'agent-runtime'),
  mcp('MCP 工具服务', 'mcp'),
  plugins('插件与扩展', 'plugins'),
  hosts('本机与远程主机', 'hosts'),
  local('本机环境与更新', 'local'),
  appearance('外观与主题', 'appearance'),
  permissions('权限管理', 'permissions'),
  phone('操控手机', 'phone'),
  diagnostics('运行诊断', 'diagnostics'),
  about('关于与更新', 'about'),
  webui('官方网页版', 'webui');

  const SettingsSection(this.title, this.manifestId);
  final String title;
  final String manifestId;

  static SettingsSection? fromManifestId(String id) {
    for (final v in SettingsSection.values) {
      if (v.manifestId == id) return v;
    }
    return null;
  }
}

/// Natural Chinese & English keyword alias map so searching e.g. "无障碍", "代理", "中转",
/// "Base URL", "备份", "电池", "Token" or "深色" always locates the right Settings section.
const Map<SettingsSection, String> kSettingsSearchAliases = {
  SettingsSection.account: '账号 登录 余额 充值 account balance sign in',
  SettingsSection.general:
      '通用 对话 权限 审批 预设 角色 折叠 字体 字号 回车 发送 换行 输入 插话 排队 代码块 preset permission language locale font enter send keyboard wrap',
  SettingsSection.model: '模型 渠道 中转 聚合 base url api key 密钥 openai claude gemini deepseek 思考深度 model provider',
  SettingsSection.webSearch: '联网 搜索 抓取 网页 web search fetch tavily brave exa',
  SettingsSection.agentRuntime: '子代理 子智能体 并发 循环 终端 沙箱 subagent sandbox bash loop',
  SettingsSection.mcp: 'mcp 工具 服务器 协议 stdio sse http server',
  SettingsSection.plugins: '插件 市场 扩展 模块 plugin market',
  SettingsSection.hosts: '主机 远程 本机 容器 引擎 更新 局域网 代理 proxy 镜像 下载源 mirror 备份 backup 缓存 槽位 分区 token 证书 桌面端 ubuntu proot tawcroot',
  SettingsSection.local:
      '本机 容器 本机引擎 引擎更新 引擎 内置连接桥 连接桥更新 gbridge 工具链 toolkit 备份 下载源 镜像 槽位 分区 ubuntu proot tawcroot mirror backup proxy',
  SettingsSection.appearance:
      '外观 主题 深色 浅色 夜间 液态 玻璃 液态玻璃 折射 色散 磨砂 纯色 光学 配色 通透 着色 柔化 高光 dark light glass theme accent liquid frosted solid refraction dispersion tint diffusion highlights',
  SettingsSection.permissions:
      '权限 无障碍 受限设置 电池 保活 悬浮窗 存储 sdcard 麦克风 通知 shizuku adb 无线调试 配对 一键开放权限 accessibility battery overlay storage wireless debugging',
  SettingsSection.phone: '操控 手机 自动化 安全护栏 急停 无障碍 safetygate phone control accessibility',
  SettingsSection.diagnostics: '诊断 日志 报错 告警 接口 模块 源码 脱敏 报告 导出 剪贴板 log error diagnostics schema sdui report export bundle',
  SettingsSection.about: '关于 更新 新版本 检查更新 版本号 apk release github changelog update version about',
  SettingsSection.webui: '官方 网页 web 浏览器',
};

/// Returns whether [section] matches a user search query by title, live summary,
/// group heading, or natural Chinese/English keyword aliases.
bool settingsSectionMatchesQuery(
  SettingsSection section, {
  required String title,
  required String summary,
  required String groupTitle,
  required String rawQuery,
  String extraAliases = '',
}) {
  final q = rawQuery.trim().toLowerCase();
  if (q.isEmpty) return true;
  final aliases = kSettingsSearchAliases[section] ?? '';
  final haystack =
      '${title.toLowerCase()} ${summary.toLowerCase()} ${groupTitle.toLowerCase()} $aliases ${extraAliases.toLowerCase()}';
  final tokens = q.split(RegExp(r'\s+')).where((t) => t.isNotEmpty);
  return tokens.every(haystack.contains);
}

/// Unified Settings Page:
/// - Phone (`< 840dp`): clean single-column list drilling into unified-header subpages
/// - Tablet (`>= 840dp`): authentic iPadOS/macOS two-pane Split-View!
class SettingsPage extends ConsumerStatefulWidget {
  const SettingsPage({
    super.key,
    this.initialSection,
    this.initialHostDetailId,
    required this.onOpenWebUi,
  });

  final SettingsSection? initialSection;
  final String? initialHostDetailId;
  final VoidCallback onOpenWebUi;

  @override
  ConsumerState<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends ConsumerState<SettingsPage> {
  late SettingsSection _selected;
  String? _hostDetailId;
  int _paneDirection = 0;
  final ValueNotifier<String> _queryNotifier = ValueNotifier<String>('');
  final _searchCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _selected = widget.initialSection ?? SettingsSection.account;
    _hostDetailId = widget.initialHostDetailId ??
        (widget.initialSection == SettingsSection.local ? 'local' : null);
    if (widget.initialSection == SettingsSection.webui) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _isTablet(context)) return;
        widget.onOpenWebUi();
      });
    }
  }

  @override
  void dispose() {
    _queryNotifier.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  bool _isTablet(BuildContext context) {
    return GbViewportMetrics.of(context).showSettingsSplitView;
  }

  void _selectSection(SettingsSection section) {
    if (_isTablet(context)) {
      if (section == SettingsSection.webui) {
        widget.onOpenWebUi();
        return;
      }
      setState(() {
        _paneDirection = 0;
        _selected = section;
        _hostDetailId = section == SettingsSection.local ? 'local' : null;
      });
    } else {
      if (section == SettingsSection.webui) {
        widget.onOpenWebUi();
        return;
      }
      Navigator.of(context).push(
        GrassBagAdaptivePageRoute<void>(
          builder: (_) => _PhoneSettingsSubpage(
            section: section,
            initialHostDetailId: section == SettingsSection.local ? 'local' : null,
            onOpenWebUi: widget.onOpenWebUi,
          ),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(
      appProvider.select(
        (s) => (
          kernel: s.kernel,
          glassTier: s.glassTier,
          hosts: s.hosts,
          activeHostId: s.activeHostId,
        ),
      ),
    );
    final state = ref.read(appProvider);
    final t = GrassBagTokens.of(context);
    final metrics = GbViewportMetrics.of(context);
    final isTab = metrics.showSettingsSplitView;

    // On Phone, render deep-linked subpages directly on Frame 0 instead of pushing a second
    // route in a post-frame callback (eliminates the jarring root-Settings list flash!).
    if (!isTab &&
        (widget.initialSection != null || widget.initialHostDetailId != null) &&
        widget.initialSection != SettingsSection.webui) {
      final targetSection = widget.initialSection ?? SettingsSection.hosts;
      return _PhoneSettingsSubpage(
        section: targetSection,
        initialHostDetailId: widget.initialHostDetailId ??
            (targetSection == SettingsSection.local ? 'local' : null),
        onOpenWebUi: widget.onOpenWebUi,
      );
    }

    if (isTab) {
      final detailHost = _hostDetailId != null
          ? state.hosts.where((h) => h.id == _hostDetailId).firstOrNull
          : null;
      final rightTitle = (_selected == SettingsSection.hosts && detailHost != null)
          ? (detailHost.isLocal ? '本机环境' : detailHost.name)
          : _selected.title;

      return ValueListenableBuilder<String>(
        valueListenable: _queryNotifier,
        builder: (_, activeQuery, __) {
          final canPopDirect = _hostDetailId == null && activeQuery.isEmpty;
          return PopScope(
            canPop: canPopDirect,
            onPopInvokedWithResult: (didPop, _) {
              if (didPop) return;
              if (_hostDetailId != null) {
                setState(() => _hostDetailId = null);
              } else if (_queryNotifier.value.isNotEmpty) {
                _searchCtrl.clear();
                _queryNotifier.value = '';
              }
            },
            child: CallbackShortcuts(
              bindings: <ShortcutActivator, VoidCallback>{
                const SingleActivator(LogicalKeyboardKey.escape): () {
                  if (_hostDetailId != null) {
                    setState(() {
                      _paneDirection = -1;
                      _hostDetailId = null;
                    });
                  } else if (_queryNotifier.value.isNotEmpty) {
                    _searchCtrl.clear();
                    _queryNotifier.value = '';
                  } else {
                    Navigator.of(context).maybePop();
                  }
                },
              },
              child: Focus(
                autofocus: true,
                child: GrassBagGlassPage(
        child: Scaffold(
          backgroundColor: Colors.transparent,
          body: Stack(
            children: [
              Row(
                children: [
                  // Left Settings Navigation — authentic Full-Height Flush Apple iPadOS Split-View
                  // Sidebar with top-left circular Liquid Glass Back button `<` + 0.5px hairline!
                  SizedBox(
                    width: metrics.isMacOs
                        ? metrics.settingsNavWidth
                        : (metrics.size.width * 0.275).clamp(284.0, 308.0),
                    child: _SettingsFlushSidebar(
                      tier: state.glassTier,
                      metrics: metrics,
                      searchCtrl: _searchCtrl,
                      queryNotifier: _queryNotifier,
                      onBack: () => Navigator.of(context).maybePop(),
                      onQueryChanged: (q) => _queryNotifier.value = q,
                      child: ValueListenableBuilder<String>(
                        valueListenable: _queryNotifier,
                        builder: (_, query, __) => _SettingsNavList(
                          isSplit: true,
                          selected: _selected,
                          query: query,
                          searchCtrl: _searchCtrl,
                          topInsetPadding: 6.0,
                          onQueryChanged: (q) => _queryNotifier.value = q,
                          onSelect: _selectSection,
                        ),
                      ),
                    ),
                  ),

                  // Right Live Secondary Detail View — Apple Readable Content Guide (720pt)
                  // Clean category title bar (zero awkward "Done" button; real actions only when needed).
                  Expanded(
                    child: GrassBagScrollProgressHost(
                      builder: (context, rightScroll) {
                        final rightMetrics = GbViewportMetrics.of(context);
                        final rightTopPad = rightMetrics.effectiveTopInset;
                        final rightBotPad = rightMetrics.bottomSafeInset;
                        return Stack(
                          children: [
                            Positioned.fill(
                              child: GrassBagSplitDetailSwitcher(
                                direction: _paneDirection,
                                child: DshSettingsViewport(
                                  sectionId: _selected.manifestId,
                                  key: PageStorageKey('settings-pane-${_selected.name}-${_hostDetailId ?? ''}'),
                                  keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                                  padding: EdgeInsets.fromLTRB(
                                    28,
                                    rightMetrics.contentTopClearance + 12.0,
                                    28,
                                    48 + rightBotPad,
                                  ),
                                  child: Center(
                                    child: ConstrainedBox(
                                      constraints: const BoxConstraints(maxWidth: 720),
                                      child: _SettingsDetailBody(
                                        section: _selected,
                                        hostDetailId: _hostDetailId,
                                        onSelectHostDetail: (id) {
                                          setState(() {
                                            _paneDirection = 1;
                                            _hostDetailId = id;
                                          });
                                        },
                                        onHostRemoved: () {
                                          setState(() {
                                            _paneDirection = -1;
                                            _hostDetailId = null;
                                          });
                                        },
                                        onOpenSection: _selectSection,
                                        onOpenWebUi: widget.onOpenWebUi,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            Positioned(
                              top: 0,
                              left: 0,
                              right: 0,
                              child: GrassBagScrollEdgeMist(
                                tier: state.glassTier,
                                topPad: rightTopPad,
                                scrollProgressListenable: rightScroll,
                              ),
                            ),
                            if (rightMetrics.isMacOs)
                              const Positioned(
                                top: 0,
                                left: 0,
                                right: 0,
                                child: GbMacTitlebarStrip(height: 28),
                              ),
                            Positioned(
                              top: rightMetrics.headerTopOffset,
                              left: 28,
                              right: 28,
                              child: SizedBox(
                                height: 44,
                                child: GrassBagGlassBarLayer(
                                  tier: state.glassTier,
                                  child: () {
                                    final hasBack =
                                        detailHost != null && _selected == SettingsSection.hosts;
                                    final hasTrailing =
                                        _selected == SettingsSection.permissions;

                                    if (rightMetrics.isMacOs) {
                                      final sideClearance = (hasBack || hasTrailing) ? 52.0 : 0.0;
                                      return Stack(
                                        alignment: Alignment.center,
                                        children: [
                                          if (hasBack)
                                            Align(
                                              alignment: Alignment.centerLeft,
                                              child: GrassBagGlassCircleButton(
                                                icon: CupertinoIcons.chevron_back,
                                                tooltip: '返回上一级',
                                                size: 40,
                                                iconSize: 18,
                                                tier: state.glassTier,
                                                useOwnLayer: true,
                                                onTap: () {
                                                  setState(() {
                                                    _paneDirection = -1;
                                                    _hostDetailId = null;
                                                  });
                                                },
                                              ),
                                            ),
                                          Padding(
                                            padding: EdgeInsets.symmetric(horizontal: sideClearance),
                                            child: Align(
                                              alignment: Alignment.center,
                                              child: GrassBagGlass(
                                                key: const ValueKey('settings-detail-title-pill'),
                                                tier: state.glassTier,
                                                useOwnLayer: true,
                                                elevated: false,
                                                borderRadius: 999,
                                                height: 40,
                                                padding: const EdgeInsets.symmetric(horizontal: 20),
                                                child: Row(
                                                  mainAxisSize: MainAxisSize.min,
                                                  children: [
                                                    Flexible(
                                                      child: GrassBagDirectionalTabSwitcher(
                                                        direction: _paneDirection,
                                                        duration: const Duration(milliseconds: 180),
                                                        alignment: Alignment.center,
                                                        child: Text(
                                                          rightTitle,
                                                          key: ValueKey('settings-title-$rightTitle'),
                                                          maxLines: 1,
                                                          overflow: TextOverflow.ellipsis,
                                                          textAlign: TextAlign.center,
                                                          style: TextStyle(
                                                            fontSize: 16,
                                                            fontWeight: FontWeight.w600,
                                                            letterSpacing: -0.3,
                                                            color: t.text,
                                                          ),
                                                        ),
                                                      ),
                                                    ),
                                                  ],
                                                ),
                                              ),
                                            ),
                                          ),
                                          if (hasTrailing)
                                            Align(
                                              alignment: Alignment.centerRight,
                                              child: GrassBagGlassCircleButton(
                                                icon: CupertinoIcons.refresh,
                                                tooltip: '重新检测所有权限',
                                                tier: state.glassTier,
                                                useOwnLayer: true,
                                                onTap: () => unawaited(
                                                  ref.read(appProvider.notifier).refreshPermissionsOnly(),
                                                ),
                                              ),
                                            ),
                                        ],
                                      );
                                    }

                                    // Clean Apple iPadOS Settings Detail Header aligned to the
                                    // exact 720pt Readable Content Guide: category title + real
                                    // functional actions only (zero awkward "完成" button!).
                                    return Center(
                                      child: ConstrainedBox(
                                        constraints: const BoxConstraints(maxWidth: 720),
                                        child: Row(
                                          children: [
                                            if (hasBack) ...[
                                              GrassBagGlassCircleButton(
                                                icon: CupertinoIcons.chevron_back,
                                                tooltip: '返回上一级',
                                                size: 40,
                                                iconSize: 18,
                                                tier: state.glassTier,
                                                useOwnLayer: true,
                                                onTap: () {
                                                  setState(() {
                                                    _paneDirection = -1;
                                                    _hostDetailId = null;
                                                  });
                                                },
                                              ),
                                              const SizedBox(width: 10),
                                            ],
                                            Expanded(
                                              child: Align(
                                                alignment: Alignment.centerLeft,
                                                child: KeyedSubtree(
                                                  key: const ValueKey('settings-detail-title-pill'),
                                                  child: GrassBagDirectionalTabSwitcher(
                                                    direction: _paneDirection,
                                                    duration: const Duration(milliseconds: 180),
                                                    alignment: Alignment.centerLeft,
                                                    child: Text(
                                                      rightTitle,
                                                      key: ValueKey('settings-title-$rightTitle'),
                                                      maxLines: 1,
                                                      overflow: TextOverflow.ellipsis,
                                                      style: TextStyle(
                                                        fontSize: 22,
                                                        fontWeight: FontWeight.w700,
                                                        letterSpacing: -0.45,
                                                        color: t.text,
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                            if (hasTrailing)
                                              GrassBagGlassCircleButton(
                                                icon: CupertinoIcons.refresh,
                                                tooltip: '重新检测所有权限',
                                                size: 40,
                                                iconSize: 17,
                                                tier: state.glassTier,
                                                useOwnLayer: true,
                                                onTap: () => unawaited(
                                                  ref.read(appProvider.notifier).refreshPermissionsOnly(),
                                                ),
                                              ),
                                          ],
                                        ),
                                      ),
                                    );
                                  }(),
                                ),
                              ),
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                ],
              ),
              const GrassBagToastOverlay(bottomOffset: 28),
            ],
          ),
        ),
        ),
              ),
            ),
      );
        },
      );
    }

    // Phone / Compact Single-Column Settings: scrolled content passes directly beneath the
    // floating Liquid Glass header pills for live refraction, while GrassBagUnifiedHeader reveals
    // its compact title smoothly as the large Apple Settings title scrolls up.
    return ValueListenableBuilder<String>(
      valueListenable: _queryNotifier,
      builder: (_, activeQuery, __) => PopScope(
        canPop: activeQuery.isEmpty,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop && _queryNotifier.value.isNotEmpty) {
            _searchCtrl.clear();
            _queryNotifier.value = '';
          }
        },
        child: GrassBagGlassPage(
          child: Scaffold(
            backgroundColor: Colors.transparent,
            body: GrassBagScrollProgressHost(
              threshold: 44.0,
              builder: (context, scrollProgress) => Stack(
                children: [
                  Positioned.fill(
                    child: _SettingsNavList(
                      isSplit: false,
                      selected: _selected,
                      query: activeQuery,
                      searchCtrl: _searchCtrl,
                      topInsetPadding: metrics.contentTopClearance - 2.0,
                      scrollProgressListenable: scrollProgress,
                      onQueryChanged: (q) => _queryNotifier.value = q,
                      onSelect: _selectSection,
                    ),
                  ),
                  if (!GbPageScope.nativeChrome(context))
                    Positioned(
                      top: 0,
                      left: 0,
                      right: 0,
                      child: GrassBagUnifiedHeader(
                        title: '设置',
                        tier: state.glassTier,
                        scrollProgressListenable: scrollProgress,
                        revealTitleOnScroll: true,
                        onBack: () => Navigator.of(context).pop(),
                      ),
                    ),
                  GrassBagToastOverlay(bottomOffset: 28),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _PhoneSettingsSubpage extends ConsumerStatefulWidget {
  const _PhoneSettingsSubpage({
    required this.section,
    this.initialHostDetailId,
    required this.onOpenWebUi,
  });

  final SettingsSection section;
  final String? initialHostDetailId;
  final VoidCallback onOpenWebUi;

  @override
  ConsumerState<_PhoneSettingsSubpage> createState() => _PhoneSettingsSubpageState();
}

class _PhoneSettingsSubpageState extends ConsumerState<_PhoneSettingsSubpage> {
  String? _hostDetailId;
  int _drillDir = 1;

  @override
  void initState() {
    super.initState();
    _hostDetailId = widget.initialHostDetailId;
  }

  void _setHostDetailId(String? id) {
    if (_hostDetailId == id) return;
    setState(() {
      _drillDir = id != null ? 1 : -1;
      _hostDetailId = id;
    });
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(
      appProvider.select(
        (s) => (
          kernel: s.kernel,
          glassTier: s.glassTier,
          hosts: s.hosts,
        ),
      ),
    );
    final state = ref.read(appProvider);
    final metrics = GbViewportMetrics.of(context);
    final botPad = metrics.bottomSafeInset;
    final host = _hostDetailId != null
        ? state.hosts.where((h) => h.id == _hostDetailId).firstOrNull
        : null;
    final title = (widget.section == SettingsSection.hosts && host != null)
        ? (host.isLocal ? '本机环境' : host.name)
        : widget.section.title;

    final nativeBar = GbPageScope.nativeChrome(context) &&
        DshSettingsViewport.supportsSection(widget.section.manifestId);
    final canPopDirect = _hostDetailId == null || widget.section != SettingsSection.hosts;
    return PopScope(
      canPop: canPopDirect,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _hostDetailId != null && widget.section == SettingsSection.hosts) {
          _setHostDetailId(null);
        }
      },
      child: GrassBagGlassPage(
        child: Scaffold(
          backgroundColor: Colors.transparent,
          body: GrassBagScrollProgressHost(
            builder: (context, scrollProgress) => Stack(
              children: [
                Positioned.fill(
                  child: GrassBagDirectionalTabSwitcher(
                    direction: _drillDir,
                    duration: const Duration(milliseconds: 180),
                    child: DshSettingsViewport(
                      sectionId: widget.section.manifestId,
                      phoneBar: !nativeBar ? null : (
                        title: title,
                        top: metrics.effectiveTopInset + 12,
                        fallback: GrassBagUnifiedHeader(
                          title: title, tier: state.glassTier,
                          scrollProgressListenable: scrollProgress,
                          onBack: () => Navigator.of(context).maybePop(),
                        ),
                      ),
                      key: PageStorageKey('phone-settings-${widget.section.name}-${_hostDetailId ?? ''}'),
                      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                      physics: const BouncingScrollPhysics(
                        parent: AlwaysScrollableScrollPhysics(),
                      ),
                      padding: EdgeInsets.fromLTRB(
                        16,
                        metrics.contentTopClearance + 6.0,
                        16,
                        44 + botPad,
                      ),
                      child: _SettingsDetailBody(
                        section: widget.section,
                        hostDetailId: _hostDetailId,
                        onSelectHostDetail: _setHostDetailId,
                        onHostRemoved: () => _setHostDetailId(null),
                        onOpenSection: (sec) {
                          if (sec == SettingsSection.webui) {
                            widget.onOpenWebUi();
                            return;
                          }
                          Navigator.of(context).push(
                            GrassBagAdaptivePageRoute<void>(
                              builder: (_) => _PhoneSettingsSubpage(
                                section: sec,
                                initialHostDetailId: sec == SettingsSection.local ? 'local' : null,
                                onOpenWebUi: widget.onOpenWebUi,
                              ),
                            ),
                          );
                        },
                        onOpenWebUi: widget.onOpenWebUi,
                      ),
                    ),
                  ),
                ),
                if (!nativeBar)
                  Positioned(
                    top: 0,
                    left: 0,
                    right: 0,
                    child: GrassBagUnifiedHeader(
                      title: title,
                      tier: state.glassTier,
                      scrollProgressListenable: scrollProgress,
                      trailing: widget.section == SettingsSection.permissions
                          ? GrassBagGlassCircleButton(
                              icon: CupertinoIcons.refresh,
                              tooltip: '重新检测所有权限',
                              tier: state.glassTier,
                              useOwnLayer: false,
                              onTap: () => unawaited(
                                ref.read(appProvider.notifier).refreshPermissionsOnly(),
                              ),
                            )
                          : null,
                      onBack: () {
                        if (_hostDetailId != null && widget.section == SettingsSection.hosts) {
                          _setHostDetailId(null);
                        } else {
                          Navigator.of(context).pop();
                        }
                      },
                    ),
                  ),
                GrassBagToastOverlay(bottomOffset: 28),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SettingsNavList extends ConsumerWidget {
  const _SettingsNavList({
    required this.isSplit,
    required this.selected,
    required this.query,
    required this.searchCtrl,
    this.topInsetPadding = 6,
    this.scrollProgressListenable,
    required this.onQueryChanged,
    required this.onSelect,
  });

  final bool isSplit;
  final SettingsSection selected;
  final String query;
  final TextEditingController searchCtrl;
  final double topInsetPadding;
  final ValueListenable<double>? scrollProgressListenable;
  final ValueChanged<String> onQueryChanged;
  final ValueChanged<SettingsSection> onSelect;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(
      appProvider.select(
        (s) => (
          kernel: s.kernel,
          glassTier: s.glassTier,
          isDark: s.isDark,
          accent: s.accent,
          hosts: s.hosts,
          activeHostId: s.activeHostId,
          connectionPhase: s.connectionPhase,
          hydratingDomains: s.hydratingDomains,
          dshNamespaces: s.dshNamespaces,
          dshSettingsSections: s.dshSettingsSections,
          presets: s.presets,
          permissionTiers: s.permissionTiers,
          activePresetId: s.activePresetId,
          activePermissionId: s.activePermissionId,
          modelName: s.modelName,
          effectiveActiveModelId: s.effectiveActiveModelEntry?.id,
          activeModelId: s.activeModelId,
          hasAvailableModels: s.hasAvailableModels,
          plugins: s.plugins,
          mcpServers: s.mcpServers,
          recentErrors: s.recentErrors,
          liveCapabilities: s.liveCapabilities,
          accountSnapshot: s.accountSnapshot,
          providerCredentials: s.providerCredentials,
          routableProvidersCount: s.routableProviders.length,
          nativeRuntimeStatus: s.nativeRuntimeStatus,
          nativePermissions: s.nativePermissions,
          phoneAccessibility: s.phoneAccessibility,
          phoneOverlay: s.phoneOverlay,
          phoneShizuku: s.phoneShizuku,
          appVersionLabel: s.appVersionLabel,
          hasAppUpdate: s.hasAppUpdate,
          hasUnignoredAppUpdate: s.hasUnignoredAppUpdate,
          appUpdateVersion: s.appUpdateInfo?.versionName,
        ),
      ),
    );
    final state = ref.read(appProvider);
    final kernel = state.kernel;
    final kernelShortName = kernel.kernelShortName;
    final t = GrassBagTokens.of(context);
    final local = state.localHost;
    final curHost = state.activeHost;
    final q = query.trim().toLowerCase();
    final nsMap = {for (final n in state.effectiveDshNamespaces) n.ns: n};

    // Build dynamic kernel menu items directly from `GET /gbridge/v1/settings/manifest`!
    final manifestSections = state.dshSettingsSections;
    final dynamicDshCore = <(SettingsSection, IconData, Color, String, String, bool)>[];
    final dynamicDshCaps = <(SettingsSection, IconData, Color, String, String, bool)>[];

    String liveSummaryFor(SettingsSection sec) {
      return switch (sec) {
        SettingsSection.general => '${state.activePreset.name} · ${state.activePermission.name}',
        SettingsSection.model => (state.isDshConnected &&
                !state.hydratingDomains &&
                !state.hasAvailableModels &&
                state.routableProviders.isEmpty)
            ? '去配置'
            : (state.hydratingDomains && !state.hasAvailableModels
                ? '同步中…'
                : (state.effectiveActiveModelEntry?.name ??
                    (state.modelName.isEmpty ? '未配置' : state.modelName))),
        SettingsSection.webSearch => () {
            final sp = kernel.settingsPort.readWebSearchProvider(
              nsMap[kernel.webSearchExtensionId]?.value,
            );
            return sp.isNotEmpty ? sp : '按需配置';
          }(),
        SettingsSection.agentRuntime => () {
            final depth = kernel.settingsPort.readSubagentMaxDepth(
              nsMap[kernel.subagentExtensionId]?.value,
            );
            final par = kernel.settingsPort.readMaxParallelToolCalls(
              nsMap[kernel.agentLoopExtensionId]?.value,
            );
            if (depth != null || par != null) {
              return '深度 ${depth ?? '-'} · 并发 ${par ?? '-'}';
            }
            return '子代理与终端';
          }(),
        SettingsSection.mcp => () {
            final cfgCount = kernel.settingsPort.readConfiguredMcpServerCount(
              nsMap[kernel.mcpExtensionId]?.value,
            );
            final liveCount = state.mcpServers.length;
            final total = liveCount > cfgCount ? liveCount : cfgCount;
            return total > 0 ? '$total 个服务' : '未配置';
          }(),
        SettingsSection.plugins => () {
            final installed = state.plugins.where((p) => !p.isHiddenCore && p.installed);
            if (installed.isEmpty) return '插件市场';
            final enabledCount = installed.where((p) => p.enabled).length;
            return '已启用 $enabledCount 个';
          }(),
        _ => '',
      };
    }

    (IconData, Color) visualFor(SettingsSection sec) => switch (sec) {
          SettingsSection.general => (
              CupertinoIcons.chat_bubble_2_fill,
              t.isDark ? const Color(0xFF7FA3F2) : const Color(0xFF425EA8),
            ),
          SettingsSection.model => (
              CupertinoIcons.sparkles,
              t.primary,
            ),
          SettingsSection.webSearch => (
              CupertinoIcons.globe,
              t.isDark ? const Color(0xFF56C2B2) : const Color(0xFF2D746D),
            ),
          SettingsSection.agentRuntime => (
              CupertinoIcons.person_2_fill,
              t.isDark ? const Color(0xFF4AC885) : const Color(0xFF1F9D63),
            ),
          SettingsSection.mcp => (
              CupertinoIcons.antenna_radiowaves_left_right,
              t.isDark ? const Color(0xFFF0B24C) : const Color(0xFFB86C11),
            ),
          SettingsSection.plugins => (
              CupertinoIcons.square_stack_3d_up_fill,
              t.isDark ? const Color(0xFFA993DE) : const Color(0xFF6B5B8E),
            ),
          _ => (CupertinoIcons.slider_horizontal_3, t.text2),
        };

    bool permissionSummary(SettingsSection sec) =>
        sec == SettingsSection.general || sec == SettingsSection.permissions;

    bool needsBadgeFor(SettingsSection sec) =>
        (sec == SettingsSection.general && state.activePermission.risky) ||
        sec == SettingsSection.model &&
        state.isDshConnected &&
        !state.hydratingDomains &&
        !state.hasAvailableModels &&
        state.routableProviders.isEmpty;

    if (manifestSections.isNotEmpty) {
      for (final ms in manifestSections) {
        if (ms.id == 'account') continue; // Represented by top Hero Card
        final sec = SettingsSection.fromManifestId(ms.id);
        if (sec == null) continue;
        final vis = visualFor(sec);
        final item = (sec, vis.$1, vis.$2, ms.title, liveSummaryFor(sec), needsBadgeFor(sec));
        if (kernel.isCoreSettingsManifestGroup(ms.group)) {
          dynamicDshCore.add(item);
        } else {
          dynamicDshCaps.add(item);
        }
      }
    } else {
      // Offline / pre-hydration defaults matching kernel WebUI sections
      for (final sec in const [SettingsSection.general, SettingsSection.model]) {
        final vis = visualFor(sec);
        dynamicDshCore.add((sec, vis.$1, vis.$2, sec.title, liveSummaryFor(sec), needsBadgeFor(sec)));
      }
      for (final sec in const [
        SettingsSection.webSearch,
        SettingsSection.agentRuntime,
        SettingsSection.mcp,
        SettingsSection.plugins,
      ]) {
        final vis = visualFor(sec);
        dynamicDshCaps.add((sec, vis.$1, vis.$2, sec.title, liveSummaryFor(sec), false));
      }
    }

    final perms = state.nativePermissions;
    final deviceItems = <(SettingsSection, IconData, Color, String, String, bool)>[
      (
        SettingsSection.hosts,
        CupertinoIcons.tray_2_fill,
        (curHost.isLocal && local.hasLocalUpdates)
            ? (t.isDark ? const Color(0xFFF0B24C) : const Color(0xFFB86C11))
            : (t.isDark ? const Color(0xFF63B4E4) : const Color(0xFF236185)),
        '本机与远程主机',
        curHost.needsAuth
            ? '待授权'
            : (curHost.lastError != null
                ? '连接异常'
                : ((curHost.isLocal && local.hasLocalUpdates)
                    ? '本机可更新 v${local.dshLatest}'
                    : (curHost.isLocal && GrassBagNativeBridge.instance.supportsMobileContainer
                        ? state.hostStatusBadge(local)
                        : '${curHost.name} · ${state.hosts.length} 台'))),
        (!curHost.isConnectedUsable && !curHost.needsAuth) ||
            state.hostHasError(curHost) ||
            (curHost.isLocal && local.hasLocalUpdates) ||
            (curHost.isLocal &&
                GrassBagNativeBridge.instance.supportsMobileContainer &&
                !state.nativeRuntimeStatus.initialized),
      ),
      (
        SettingsSection.appearance,
        CupertinoIcons.paintbrush_fill,
        t.isDark ? const Color(0xFF8C98F2) : const Color(0xFF535EC0),
        '外观与主题',
        '${state.accent.label} · ${state.glassTier.label}',
        false,
      ),
      (
        SettingsSection.permissions,
        CupertinoIcons.checkmark_shield_fill,
        GrassBagNativeBridge.instance.isAndroidNative && perms.accessibilityNeedsRetoggle
            ? t.err
            : (t.isDark ? const Color(0xFF4AC885) : const Color(0xFF1F9D63)),
        '权限管理',
        GrassBagNativeBridge.instance.isAndroidNative
            ? (perms.accessibilityNeedsRetoggle
                ? '无障碍未绑定'
                : '${perms.grantedCoreCount}/6 已授权')
            : () {
                final tierName = state.effectivePermissionTiers
                        .where((p) => p.id == state.activePermissionId)
                        .firstOrNull
                        ?.name ??
                    '标准审批';
                final prefixCount = state.sessionAllowedCommandPrefixes.length;
                return prefixCount > 0 ? '$tierName · $prefixCount 项放行' : tierName;
              }(),
        GrassBagNativeBridge.instance.isAndroidNative &&
            (perms.accessibilityNeedsRetoggle || !perms.accessibilityEnabled),
      ),
      if (GrassBagNativeBridge.instance.isAndroidNative)
        (
          SettingsSection.phone,
          CupertinoIcons.device_phone_portrait,
          t.isDark ? const Color(0xFF56C2B2) : const Color(0xFF2D746D),
          '操控手机',
          perms.accessibilityEnabled
              ? '无障碍可用'
              : (perms.accessibilityNeedsRetoggle ? '需重开无障碍' : '未授权'),
          perms.accessibilityNeedsRetoggle,
        ),
      (
        SettingsSection.diagnostics,
        CupertinoIcons.waveform_path_ecg,
        t.isDark ? const Color(0xFF64B0EB) : const Color(0xFF2B7FC3),
        '运行诊断',
        state.recentErrors.isNotEmpty
            ? '${state.recentErrors.length} 条告警'
            : (state.liveCapabilities != null
                ? '${state.liveCapabilities!.endpointsCount} 项接口正常'
                : '未连接'),
        state.recentErrors.isNotEmpty || state.liveCapabilities == null,
      ),
      (
        SettingsSection.about,
        CupertinoIcons.info_circle_fill,
        t.primary,
        GrassBagAppleNativeUi.isIosOrIpad ? '关于 GrassBag' : '关于与更新',
        !GrassBagAppleNativeUi.isIosOrIpad && state.hasAppUpdate && state.appUpdateInfo != null
            ? '发现 v${state.appUpdateInfo!.versionName}'
            : 'v${state.appVersionLabel}',
        !GrassBagAppleNativeUi.isIosOrIpad && state.hasUnignoredAppUpdate,
      ),
      (
        SettingsSection.webui,
        CupertinoIcons.macwindow,
        t.isDark ? const Color(0xFF56C2B2) : const Color(0xFF2D746D),
        '官方网页版',
        '完整 Web 界面',
        false,
      ),
    ];

    final hostDisconnected = !state.isDshConnected ||
        !curHost.isConnectedUsable ||
        state.hostHasError(curHost) ||
        curHost.needsAuth;
    final hostItem = deviceItems.first;
    final otherDeviceItems = deviceItems.skip(1).toList(growable: false);

    // The local detail normally lives under Hosts. Make it searchable directly
    // without adding a second permanent host row or switching the active host.
    final searchLocal = q.isNotEmpty &&
        GrassBagNativeBridge.instance.supportsMobileContainer &&
        !manifestSections.any((section) => section.id == SettingsSection.local.manifestId);
    final groups = [
      if (searchLocal)
        ('本机', [
          (
            SettingsSection.local,
            CupertinoIcons.device_phone_portrait,
            t.primary,
            SettingsSection.local.title,
            '$kernelShortName 引擎、连接桥与工具链',
            false,
          ),
        ]),
      if (hostDisconnected) ('连接与主机', [hostItem]),
      if (dynamicDshCore.isNotEmpty) (kernel.coreSettingsGroupTitle, dynamicDshCore),
      if (dynamicDshCaps.isNotEmpty) (kernel.capabilitiesGroupTitle, dynamicDshCaps),
      (isSplit && hostDisconnected ? '外观与本机' : '连接与本机',
          hostDisconnected ? otherDeviceItems : deviceItems),
    ];

    String extraSearchAliasesFor(SettingsSection section) => switch (section) {
          SettingsSection.hosts || SettingsSection.local =>
            '$kernelShortName $kernelShortName引擎 ${kernel.cliBinaryName} ${kernel.descriptor.bridgePackageName}',
          _ => '',
        };

    final accountSearchHaystack =
        '${kSettingsSearchAliases[SettingsSection.account]} ${kernel.accountSectionTitle} ${kernel.accountDisplayName} ${state.accountSummaryLabel}'
            .toLowerCase();
    final accountTokens = q.split(RegExp(r'\s+')).where((t) => t.isNotEmpty);
    final accountMatchesSearch = q.isEmpty || accountTokens.every(accountSearchHaystack.contains);

    final matchedSections = <SettingsSection>[
      if (accountMatchesSearch) SettingsSection.account,
      for (final g in groups)
        for (final it in g.$2)
          if (settingsSectionMatchesQuery(
            it.$1,
            title: it.$4,
            summary: it.$5,
            groupTitle: g.$1,
            rawQuery: q,
            extraAliases: extraSearchAliasesFor(it.$1),
          ))
            it.$1,
    ];
    final hasAnySearchHit = q.isEmpty || matchedSections.isNotEmpty;
    final configuredCount = state.providerCredentials.where((p) => p.configured).length;
    final accountSummary = configuredCount == 0
        ? state.accountSummaryLabel
        : '${state.accountSummaryLabel} · $configuredCount 个渠道';
    final useSubtitles = MediaQuery.textScalerOf(context).scale(15) > 18 ||
        MediaQuery.sizeOf(context).width < 360;
    bool summaryBelow(SettingsSection section) =>
        useSubtitles || permissionSummary(section) || section == SettingsSection.local;

    Widget buildGrassBagMenu() => ListView(
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      physics: const BouncingScrollPhysics(
        parent: AlwaysScrollableScrollPhysics(),
      ),
      padding: EdgeInsets.fromLTRB(
        isSplit
            ? GrassBagPageTransitionsBuilder.kPadSidebarInnerPadding +
                MediaQuery.viewPaddingOf(context).left
            : 16,
        topInsetPadding,
        isSplit ? GrassBagPageTransitionsBuilder.kPadSidebarInnerPadding : 16,
        isSplit
            ? math.max(
                GrassBagPageTransitionsBuilder.kPadSidebarInnerPadding,
                MediaQuery.viewPaddingOf(context).bottom + 12.0,
              )
            : 40 + MediaQuery.viewPaddingOf(context).bottom,
      ),
      children: [
        if (!isSplit) ...[
          GrassBagLargeScrollTitle(
            title: '设置',
            padding: const EdgeInsets.fromLTRB(4, 2, 4, 12),
            scrollProgressListenable: scrollProgressListenable,
          ),
          // Layer-1 Fresnel search capsule inside scrolling ListView (zero scrolling GPU readback!)
          GrassBagGlassSearchBar(
            controller: searchCtrl,
            placeholder: '搜索设置',
            tier: state.glassTier,
            insideGlass: true,
            onChanged: onQueryChanged,
            onSubmitted: (_) {
              if (q.isNotEmpty && matchedSections.length == 1) {
                FocusScope.of(context).unfocus();
                onSelect(matchedSections.first);
              }
            },
          ),
          const SizedBox(height: 14),
        ],

        // Minimalist iOS 27 Account & Host Overview:
        // - Phone: elevated GrassBagCard hero
        // - Pad Split-View: frameless Apple iPadOS 27 account & status strip (zero nested grey boxes!)
        if (accountMatchesSearch) ...[
          () {
            final isConnecting = state.hostIsConnecting(curHost);
            final isHealthy = state.hostIsHealthy(curHost);
            final isError = state.hostHasError(curHost);
            final isDirectOnline = !curHost.isLocal && !curHost.bridged && curHost.directMode && curHost.online;
            final isBridgedOnline = curHost.isLocal ? state.hostIsHealthy(local) : (curHost.bridged && isHealthy);

            final Color heroStatusColor;
            final Color heroStatusBg;
            final String heroStatusLabel;
            if (isConnecting) {
              heroStatusColor = t.primary;
              heroStatusBg = t.primarySoft;
              heroStatusLabel = state.connectionPhase == ConnectionPhase.reconnecting ? '重连中' : '连接中';
            } else if (isBridgedOnline) {
              heroStatusColor = t.ok;
              heroStatusBg = t.okSoft;
              heroStatusLabel = curHost.isLocal
                  ? 'v${local.dshVersion} 运行中'
                  : '增强模式';
            } else if (isDirectOnline) {
              heroStatusColor = t.primary;
              heroStatusBg = t.primarySoft;
              heroStatusLabel = '原生直连';
            } else if (curHost.needsAuth) {
              heroStatusColor = t.warn;
              heroStatusBg = t.warnSoft;
              heroStatusLabel = '待授权';
            } else if (isError) {
              heroStatusColor = t.err;
              heroStatusBg = t.errSoft;
              heroStatusLabel = curHost.isLocal ? state.hostStatusBadge(local) : '连接异常';
            } else if (!curHost.isLocal && curHost.online) {
              heroStatusColor = t.ok;
              heroStatusBg = t.okSoft;
              heroStatusLabel = '基础模式';
            } else {
              heroStatusColor = t.warn;
              heroStatusBg = t.warnSoft;
              heroStatusLabel = curHost.isLocal ? state.hostStatusBadge(local) : '未连接';
            }

            final hostTitle = curHost.isLocal ? '本机' : curHost.name;
            final heroTier = resolveAmbientGlassTier(context);
            final heroSolid = heroTier == GrassBagGlassTier.solid;
            final heroLiquid = heroTier == GrassBagGlassTier.liquid;
            final heroFrosted = heroTier == GrassBagGlassTier.frosted;
            final heroHighContrast =
                MediaQuery.maybeHighContrastOf(context) ?? false;
            final heroUseSolidRim = heroSolid || heroHighContrast;

            if (isSplit) {
              final accountSelected = selected == SettingsSection.account;
              final (_, selEnd) = _padSelectedAccentColors(t);
              final selectedBase = t.isDark ? selEnd : t.primary;
              const innerR = GrassBagPageTransitionsBuilder.kPadSidebarInnerRadius;
              final Color cardFill = accountSelected
                  ? (heroUseSolidRim
                      ? selectedBase
                      : selectedBase.withValues(
                          alpha: heroLiquid ? 0.80 : 0.89,
                        ))
                  : (heroHighContrast
                      ? (t.isDark
                          ? Colors.white.withValues(alpha: 0.14)
                          : Colors.white.withValues(alpha: 0.92))
                      : (heroSolid
                          ? (t.isDark
                              ? Colors.white.withValues(alpha: 0.095)
                              : Colors.white.withValues(alpha: 0.88))
                          : (t.isDark
                              ? Colors.white.withValues(
                                  alpha: heroLiquid ? 0.052 : 0.082,
                                )
                              : Colors.white.withValues(
                                  alpha: heroLiquid ? 0.56 : 0.72,
                                ))));
              final Color avatarFill = accountSelected
                  ? Colors.white.withValues(
                      alpha: heroUseSolidRim
                          ? 0.24
                          : (heroLiquid ? 0.19 : 0.23),
                    )
                  : (heroUseSolidRim
                      ? selectedBase
                      : selectedBase.withValues(
                          alpha: heroLiquid ? 0.86 : 0.94,
                        ));
              final Color splitDotCutout = heroUseSolidRim
                  ? (accountSelected ? selectedBase : t.cardSolid)
                  : (accountSelected
                      ? selectedBase.withValues(
                          alpha: heroLiquid ? 0.48 : 0.64,
                        )
                      : t.cardSolid.withValues(
                          alpha: heroLiquid ? 0.36 : 0.54,
                        ));
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: GrassBagSpringTap(
                      key: const ValueKey('settings-hero-account-row'),
                      onTap: () => onSelect(SettingsSection.account),
                      pressedScale: 0.985,
                      borderRadius: innerR,
                      enablePointerGlow: false,
                      haptic: true,
                      child: CustomPaint(
                        key: const ValueKey('settings-split-account-rim'),
                        foregroundPainter: heroUseSolidRim
                            ? null
                            : GrassBagFresnelRimPainter(
                                isDark: t.isDark,
                                borderRadius: innerR,
                                tinted: accountSelected,
                                accent: accountSelected ? t.primaryHi : null,
                                frosted: heroFrosted,
                                paintTopSheen: false,
                                strokeWidth: accountSelected
                                    ? (heroLiquid ? 0.85 : 0.95)
                                    : (heroLiquid ? 0.62 : 0.72),
                              ),
                        child: AnimatedContainer(
                          key: accountSelected
                              ? const ValueKey('settings-split-selected-rail')
                              : null,
                          duration: GrassBagMotion.duration(
                            context,
                            const Duration(milliseconds: 160),
                          ),
                          curve: Curves.easeOutCubic,
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                          decoration: ShapeDecoration(
                            color: cardFill,
                            shape: RoundedSuperellipseBorder(
                              borderRadius: BorderRadius.circular(innerR),
                              side: (accountSelected && heroUseSolidRim)
                                  ? BorderSide(
                                      color: heroHighContrast
                                          ? (t.isDark
                                              ? Colors.white.withValues(alpha: 0.78)
                                              : Colors.black.withValues(alpha: 0.34))
                                          : Colors.white.withValues(
                                              alpha: t.isDark ? 0.22 : 0.28,
                                            ),
                                      width: heroHighContrast ? 1.2 : 0.85,
                                    )
                                  : BorderSide.none,
                            ),
                          ),
                          child: Row(
                            children: [
                              SizedBox(
                                key: const ValueKey('settings-hero-avatar-badge'),
                                width: 44,
                                height: 44,
                                child: Stack(
                                  clipBehavior: Clip.none,
                                  children: [
                                    CustomPaint(
                                      key: const ValueKey('settings-split-avatar-rim'),
                                      foregroundPainter: heroUseSolidRim
                                          ? null
                                          : GrassBagFresnelRimPainter(
                                              isDark: t.isDark,
                                              isCircle: true,
                                              tinted: !accountSelected,
                                              accent: accountSelected
                                                  ? Colors.white
                                                  : t.primaryHi,
                                              frosted: heroFrosted,
                                              paintTopSheen: false,
                                              strokeWidth: heroLiquid ? 0.75 : 0.85,
                                            ),
                                      child: Container(
                                        width: 44,
                                        height: 44,
                                        decoration: BoxDecoration(
                                          color: avatarFill,
                                          shape: BoxShape.circle,
                                          border: heroUseSolidRim
                                              ? Border.all(
                                                  color: accountSelected
                                                      ? Colors.white.withValues(alpha: 0.44)
                                                      : (t.isDark
                                                          ? Colors.white.withValues(alpha: 0.24)
                                                          : Colors.black.withValues(alpha: 0.14)),
                                                  width: heroHighContrast ? 1.15 : 0.8,
                                                )
                                              : null,
                                        ),
                                        alignment: Alignment.center,
                                        child: Text(
                                          kernel.accountBadgeLabel,
                                          style: const TextStyle(
                                            fontSize: 15,
                                            fontWeight: FontWeight.w700,
                                            letterSpacing: -0.25,
                                            color: Colors.white,
                                          ),
                                        ),
                                      ),
                                    ),
                                    Positioned(
                                      right: 0,
                                      bottom: 0,
                                      child: CustomPaint(
                                        key: const ValueKey('settings-hero-online-dot-rim'),
                                        foregroundPainter: heroUseSolidRim
                                            ? null
                                            : GrassBagFresnelRimPainter(
                                                isDark: t.isDark,
                                                isCircle: true,
                                                frosted: heroFrosted,
                                                paintTopSheen: false,
                                                strokeWidth: 0.55,
                                              ),
                                        child: Container(
                                          key: const ValueKey('settings-hero-online-dot'),
                                          width: 11.5,
                                          height: 11.5,
                                          decoration: BoxDecoration(
                                            color: heroStatusColor,
                                            shape: BoxShape.circle,
                                            border: Border.all(
                                              color: splitDotCutout,
                                              width: heroUseSolidRim
                                                  ? (heroHighContrast ? 2.0 : 1.8)
                                                  : (heroLiquid ? 1.2 : 1.4),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                      kernel.accountSectionTitle,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 15.5,
                                        fontWeight: FontWeight.w600,
                                        letterSpacing: -0.25,
                                        color: accountSelected ? Colors.white : t.text,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      accountSummary,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 12,
                                        color: accountSelected
                                            ? Colors.white.withValues(alpha: 0.86)
                                            : t.text2,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              Icon(
                                CupertinoIcons.chevron_right,
                                size: 13,
                                color: accountSelected
                                    ? Colors.white.withValues(alpha: 0.82)
                                    : t.text3.withValues(alpha: 0.65),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (q.isEmpty) ...[
                    const SizedBox(height: 6),
                    MouseRegion(
                      cursor: SystemMouseCursors.click,
                      child: GrassBagSpringTap(
                        key: const ValueKey('settings-hero-host-pill'),
                        onTap: () => onSelect(SettingsSection.hosts),
                        pressedScale: 0.985,
                        borderRadius: innerR,
                        enablePointerGlow: false,
                        haptic: true,
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7.5),
                          decoration: ShapeDecoration(
                            color: t.isDark
                                ? Colors.white.withValues(alpha: 0.04)
                                : Colors.white.withValues(alpha: 0.54),
                            shape: RoundedSuperellipseBorder(
                              borderRadius: BorderRadius.circular(innerR),
                            ),
                          ),
                          child: Row(
                            children: [
                              Expanded(
                                child: Row(
                                  key: const ValueKey('settings-hero-status-capsule'),
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    GrassBagStatusDot(
                                      size: 7,
                                      pulsing: isConnecting,
                                      color: heroStatusColor,
                                    ),
                                    const SizedBox(width: 7),
                                    Flexible(
                                      child: Text(
                                        '$hostTitle · $heroStatusLabel',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 12.2,
                                          fontWeight: FontWeight.w500,
                                          color: t.text2,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 6),
                              Icon(
                                CupertinoIcons.chevron_right,
                                size: 12,
                                color: t.text3.withValues(alpha: 0.72),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              );
            }

            return GrassBagCard(
              borderRadius: 24,
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  GrassBagSpringTap(
                    key: const ValueKey('settings-hero-account-row'),
                    onTap: () => onSelect(SettingsSection.account),
                    pressedScale: 0.985,
                    enablePointerGlow: false,
                    haptic: true,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
                      child: Row(
                        children: [
                          SizedBox(
                            key: const ValueKey('settings-hero-avatar-badge'),
                            width: 46,
                            height: 46,
                            child: Stack(
                              clipBehavior: Clip.none,
                              children: [
                                CustomPaint(
                                  key: const ValueKey('settings-hero-avatar-ring-rim'),
                                  foregroundPainter: heroUseSolidRim
                                      ? null
                                      : GrassBagFresnelRimPainter(
                                          isDark: t.isDark,
                                          isCircle: true,
                                          tinted: true,
                                          accent: t.primary,
                                          frosted: heroFrosted,
                                          paintTopSheen: false,
                                          strokeWidth: heroLiquid ? 0.85 : 0.95,
                                        ),
                                  child: Container(
                                    key: const ValueKey('settings-hero-avatar-ring'),
                                    width: 46,
                                    height: 46,
                                    decoration: BoxDecoration(
                                      color: t.primary.withValues(
                                        alpha: heroHighContrast
                                            ? (t.isDark ? 0.24 : 0.16)
                                            : (heroSolid
                                                ? (t.isDark ? 0.19 : 0.13)
                                                : (t.isDark
                                                    ? (heroLiquid ? 0.12 : 0.16)
                                                    : (heroLiquid ? 0.075 : 0.105))),
                                      ),
                                      shape: BoxShape.circle,
                                      border: heroUseSolidRim
                                          ? Border.all(
                                              color: heroHighContrast
                                                  ? t.primary.withValues(
                                                      alpha: t.isDark ? 0.72 : 0.56,
                                                    )
                                                  : t.primary.withValues(
                                                      alpha: t.isDark ? 0.36 : 0.26,
                                                    ),
                                              width: heroHighContrast ? 1.2 : 0.85,
                                            )
                                          : null,
                                    ),
                                    alignment: Alignment.center,
                                    child: Container(
                                      width: 38,
                                      height: 38,
                                      decoration: BoxDecoration(
                                        color: t.primary,
                                        shape: BoxShape.circle,
                                      ),
                                      alignment: Alignment.center,
                                      child: Text(
                                        kernel.accountBadgeLabel,
                                        style: TextStyle(
                                          fontSize: 14.5,
                                          fontWeight: FontWeight.w700,
                                          letterSpacing: -0.3,
                                          color: t.onPrimary,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                                Positioned(
                                  right: -1,
                                  bottom: -1,
                                  child: CustomPaint(
                                    key: const ValueKey('settings-hero-online-dot-rim'),
                                    foregroundPainter: heroUseSolidRim
                                        ? null
                                        : GrassBagFresnelRimPainter(
                                            isDark: t.isDark,
                                            isCircle: true,
                                            frosted: heroFrosted,
                                            paintTopSheen: false,
                                            strokeWidth: 0.6,
                                          ),
                                    child: Container(
                                      key: const ValueKey('settings-hero-online-dot'),
                                      width: 13,
                                      height: 13,
                                      decoration: BoxDecoration(
                                        color: heroStatusColor,
                                        shape: BoxShape.circle,
                                        border: Border.all(
                                          color: heroUseSolidRim
                                              ? t.cardSolid
                                              : t.cardSolid.withValues(
                                                  alpha: heroLiquid ? 0.34 : 0.52,
                                                ),
                                          width: heroUseSolidRim
                                              ? (heroHighContrast ? 2.0 : 1.8)
                                              : (heroLiquid ? 1.25 : 1.45),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  kernel.accountSectionTitle,
                                  style: TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.w600,
                                    letterSpacing: -0.25,
                                    color: t.text,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  accountSummary,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontFeatures: const [FontFeature.tabularFigures()],
                                    color: t.text2,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          Icon(
                            CupertinoIcons.chevron_right,
                            size: 14,
                            color: t.text3.withValues(alpha: 0.8),
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (q.isEmpty) ...[
                    const SizedBox(height: 12),
                    GrassBagSpringTap(
                      key: const ValueKey('settings-hero-host-pill'),
                      onTap: () => onSelect(SettingsSection.hosts),
                      pressedScale: 0.985,
                      enablePointerGlow: false,
                      haptic: true,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8.5),
                        decoration: ShapeDecoration(
                          color: t.isDark
                              ? Colors.white.withValues(alpha: 0.05)
                              : const Color(0x0A122436),
                          shape: RoundedSuperellipseBorder(
                            borderRadius: BorderRadius.circular(14),
                            side: BorderSide(color: t.sep, width: 0.5),
                          ),
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Flexible(
                                    child: Text(
                                      hostTitle,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 12.5,
                                        fontWeight: FontWeight.w600,
                                        letterSpacing: -0.1,
                                        color: t.text,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 7),
                                  Container(
                                    key: const ValueKey('settings-hero-status-capsule'),
                                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                    decoration: ShapeDecoration(
                                      color: heroStatusBg,
                                      shape: StadiumBorder(
                                        side: BorderSide(
                                          color: heroStatusColor.withValues(
                                            alpha: t.isDark ? 0.28 : 0.18,
                                          ),
                                          width: 0.5,
                                        ),
                                      ),
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        GrassBagStatusDot(
                                          size: 6,
                                          pulsing: isConnecting,
                                          color: heroStatusColor,
                                        ),
                                        const SizedBox(width: 5),
                                        Text(
                                          heroStatusLabel,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 11,
                                            fontWeight: FontWeight.w600,
                                            color: heroStatusColor,
                                            height: 1.1,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 8),
                            Text(
                              hostDisconnected ? '去连接主机' : '主机管理',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                                color: t.primary,
                              ),
                            ),
                            const SizedBox(width: 2),
                            Icon(CupertinoIcons.chevron_right, size: 12, color: t.primary),
                          ],
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            );
          }(),
          SizedBox(height: isSplit ? 4 : 16),
        ],

        for (final g in groups) ...[
          Builder(builder: (_) {
            final items = g.$2
                // On phones the account card already contains this same shortcut.
                // Keep the separate split-view selection and update indicator.
                .where((it) => q.isNotEmpty || isSplit || it.$1 != SettingsSection.hosts ||
                    (curHost.isLocal && local.hasLocalUpdates))
                .where(
                  (it) => settingsSectionMatchesQuery(
                    it.$1,
                    title: it.$4,
                    summary: it.$5,
                    groupTitle: g.$1,
                    rawQuery: q,
                  ),
                )
                .toList();
            if (items.isEmpty) return const SizedBox.shrink();
            if (isSplit) {
              // Authentic Apple iPadOS 27 frameless sidebar grouping:
              // zero heavy outer plastic boxes, generous vertical breathing room,
              // quiet 11.5pt heading, and clean single-line navigation rows!
              return Padding(
                padding: const EdgeInsets.only(top: 12, bottom: 2),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 0, 12, 5),
                      child: Text(
                        g.$1,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w500,
                          letterSpacing: 0.15,
                          color: t.text3.withValues(alpha: 0.78),
                        ),
                      ),
                    ),
                    for (final item in items)
                      _SettingsSplitNavRow(
                        section: item.$1,
                        selected: selected == item.$1,
                        icon: item.$2,
                        iconColor: item.$3,
                        title: item.$4,
                        summary: item.$5,
                        highlightSummary: item.$6,
                        onTap: () => onSelect(item.$1),
                      ),
                  ],
                ),
              );
            }
            return Padding(
              padding: const EdgeInsets.only(bottom: 16),
              child: GrassBagGroupedSection(
                header: g.$1,
                dividerIndent: 58,
                children: [
                  for (final item in items)
                    GrassBagListTile(
                      selected: false,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 15, vertical: 12),
                      leading: GrassBagSquircleIcon(
                        icon: item.$2,
                        color: item.$3,
                        size: 32,
                        iconSize: 16,
                        filled: false,
                      ),
                      title: Text(
                        item.$4,
                        maxLines: summaryBelow(item.$1) ? null : 1,
                        overflow: summaryBelow(item.$1) ? null : TextOverflow.ellipsis,
                      ),
                      // Never compress the active permission into a trailing ellipsis.
                      // The native item already uses a multiline subtitle for this same value.
                      subtitle: summaryBelow(item.$1)
                          ? Text(
                              item.$5,
                              softWrap: true,
                              style: TextStyle(
                                color: item.$6 ? t.warn : t.text2,
                                height: 1.4,
                                fontSize: 13,
                              ),
                            )
                          : null,
                      showChevron: summaryBelow(item.$1),
                      trailing: summaryBelow(item.$1)
                          ? null
                          : Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (item.$6)
                                  ConstrainedBox(
                                    constraints: const BoxConstraints(maxWidth: 132),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 8.5, vertical: 2.5),
                                      decoration: ShapeDecoration(
                                        color: t.warnSoft,
                                        shape: StadiumBorder(
                                          side: BorderSide(
                                            color: t.warn.withValues(alpha: t.isDark ? 0.26 : 0.18),
                                            width: 0.5,
                                          ),
                                        ),
                                      ),
                                      child: Text(
                                        item.$5,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          fontWeight: FontWeight.w600,
                                          color: t.warn,
                                        ),
                                      ),
                                    ),
                                  )
                                else
                                  ConstrainedBox(
                                    constraints: const BoxConstraints(maxWidth: 132),
                                    child: Text(
                                      item.$5,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      textAlign: TextAlign.right,
                                      style: TextStyle(
                                        fontSize: 12.5,
                                        fontWeight: FontWeight.w400,
                                        color: t.text3,
                                      ),
                                    ),
                                  ),
                                const SizedBox(width: 6),
                                Icon(
                                  CupertinoIcons.chevron_right,
                                  size: 13,
                                  color: t.text3.withValues(alpha: 0.7),
                                ),
                              ],
                            ),
                      onTap: () => onSelect(item.$1),
                    ),
                ],
              ),
            );
          }),
        ],
        if (!hasAnySearchHit)
          GrassBagEmptyStateCard(
            icon: CupertinoIcons.search,
            title: '没有匹配的设置',
            subtitle: '试试模型、主机或外观',
            actionLabel: '清除搜索',
            actionIcon: CupertinoIcons.xmark_circle,
            tier: state.glassTier,
            onAction: () {
              searchCtrl.clear();
              onQueryChanged('');
            },
          ),
      ],
    );

    final native = GbPageScope.of(context);
    if (native != null) {
      // Project the SAME filtered manifest and actions as the GrassBag menu.
      // No credentials, host objects or scripts cross the view boundary.
      final nativeBar = !isSplit && GbPageScope.nativeChrome(context);
      void goBack() => Navigator.of(context).maybePop();
      Widget fallback() => !nativeBar
          ? buildGrassBagMenu()
          : Stack(children: [
              Positioned.fill(child: buildGrassBagMenu()),
              Positioned(
                top: 0, left: 0, right: 0,
                child: GrassBagUnifiedHeader(
                  title: '设置', tier: state.glassTier, onBack: goBack,
                  scrollProgressListenable: scrollProgressListenable,
                  revealTitleOnScroll: true,
                ),
              ),
            ]);

      void changeQuery(Object? raw) {
        final text = raw as String;
        searchCtrl.value = TextEditingValue(
          text: text,
          selection: TextSelection.collapsed(offset: text.length),
        );
        onQueryChanged(text);
      }

      GbElementNode item(String id, SettingsSection section, String title, String summary,
          {bool warn = false, Color? tint}) =>
          GbElementNode(
            id: GbNodeId(id),
            kind: GbElement.item,
            props: {
              'title': title,
              'subtitle': summary,
              'selected': isSplit && selected == section,
              'warn': warn,
              'iconTint': (tint ?? t.primary).toARGB32(),
              'icon': switch (section) {
                SettingsSection.account => 'person.crop.circle.fill',
                SettingsSection.general => 'bubble.left.and.bubble.right.fill',
                SettingsSection.model => 'sparkles',
                SettingsSection.webSearch || SettingsSection.webui => 'globe',
                SettingsSection.agentRuntime => 'person.2.fill',
                SettingsSection.mcp => 'antenna.radiowaves.left.and.right',
                SettingsSection.plugins => 'square.stack.3d.up.fill',
                SettingsSection.hosts || SettingsSection.local => 'desktopcomputer',
                SettingsSection.appearance => 'paintpalette.fill',
                SettingsSection.permissions => 'lock.shield.fill',
                SettingsSection.phone => 'iphone',
                SettingsSection.diagnostics => 'waveform.path.ecg',
                SettingsSection.about => 'info.circle.fill',
              },
            },
            handlers: {GbInput.press: (_) => onSelect(section)},
          );

      final rows = <GbElementNode>[
        GbElementNode(
          id: const GbNodeId('settings:search'),
          kind: GbElement.search,
          props: {'value': query, 'placeholder': '搜索设置'},
          handlers: {
            GbInput.change: changeQuery,
            GbInput.submit: (v) {
              if (v == query && q.isNotEmpty && matchedSections.length == 1) {
                onSelect(matchedSections.first);
              }
            },
          },
        ),
        if (accountMatchesSearch)
          GbElementNode(
            id: const GbNodeId('settings:hero'),
            kind: GbElement.section,
            children: [
              item('settings:account', SettingsSection.account, kernel.accountSectionTitle,
                  accountSummary),
              if (q.isEmpty)
                item('settings:host', SettingsSection.hosts, hostDisconnected ? '去连接主机' : '主机管理',
                    hostItem.$5, warn: hostDisconnected, tint: hostItem.$3),
            ],
          ),
      ];
      for (final (i, group) in groups.indexed) {
        final children = <GbElementNode>[
          for (final (j, it) in group.$2.indexed)
            if ((q.isNotEmpty || it.$1 != SettingsSection.hosts) &&
                settingsSectionMatchesQuery(it.$1, title: it.$4, summary: it.$5,
                    groupTitle: group.$1, rawQuery: q,
                    extraAliases: extraSearchAliasesFor(it.$1)))
              item('settings:$i:$j:${it.$1.name}', it.$1, it.$4, it.$5, warn: it.$6, tint: it.$3),
        ];
        if (children.isNotEmpty) {
          rows.add(GbElementNode(id: GbNodeId('settings:g:$i'), kind: GbElement.section,
              props: {'header': group.$1}, children: children));
        }
      }
      if (!hasAnySearchHit) {
        rows.add(GbElementNode(id: const GbNodeId('settings:clear'), kind: GbElement.item,
          props: {'icon': 'xmark.circle', 'title': '没有匹配的设置', 'subtitle': '清除搜索'},
          handlers: {GbInput.press: (_) => changeQuery('')}));
      }
      try {
        final tree = GbSurfaceTree(GbElementNode(id: const GbNodeId('settings'), kind: GbElement.page,
            props: {
              if (!isSplit) 'navigationTitle': '设置',
              if (nativeBar) ...{
                'nativeBack': true,
                'barTop': GbViewportMetrics.of(context).effectiveTopInset + 12,
              },
            },
            handlers: {if (nativeBar) GbInput.press: (_) => goBack()},
            children: rows));
        return GbSurfaceHost(owner: searchCtrl, tree: tree,
          padding: EdgeInsets.fromLTRB(16, topInsetPadding, 16, 40 + MediaQuery.viewPaddingOf(context).bottom),
          fallback: (_) => fallback());
      } on FormatException {
        // An oversized remote manifest remains fully accessible through GrassBag.
        return fallback();
      }
    }

    return buildGrassBagMenu();
  }
}

class _SettingsDetailBody extends ConsumerWidget {
  const _SettingsDetailBody({
    required this.section,
    required this.hostDetailId,
    required this.onSelectHostDetail,
    required this.onHostRemoved,
    this.onOpenSection,
    required this.onOpenWebUi,
  });

  final SettingsSection section;
  final String? hostDetailId;
  final ValueChanged<String> onSelectHostDetail;
  final VoidCallback onHostRemoved;
  final ValueChanged<SettingsSection>? onOpenSection;
  final VoidCallback onOpenWebUi;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Narrow section-aware watch: self-contained ConsumerWidget sections return `null`
    // for `sectionPayload` so parent `_SettingsDetailBody` skips redundant outer rebuilds!
    ref.watch(
      appProvider.select(
        (s) => (
          kernel: s.kernel,
          glassTier: s.glassTier,
          isDark: s.isDark,
          accent: s.accent,
          hosts: hostDetailId != null ||
                  section == SettingsSection.hosts ||
                  section == SettingsSection.local
              ? s.hosts
              : null,
          activeHostId: s.activeHostId,
          connectionPhase: s.connectionPhase,
          dshSettingsSections: section == SettingsSection.webSearch ||
                  section == SettingsSection.agentRuntime ||
                  section == SettingsSection.plugins
              ? s.dshSettingsSections
              : null,
          sectionPayload: switch (section) {
            SettingsSection.general ||
            SettingsSection.model ||
            SettingsSection.webSearch ||
            SettingsSection.agentRuntime ||
            SettingsSection.mcp ||
            SettingsSection.permissions ||
            SettingsSection.phone ||
            SettingsSection.plugins =>
              null,
            SettingsSection.account => (
                s.accountSnapshot,
                s.accountSigningIn,
                s.providerCredentials,
                s.routableProviders,
              ),
            SettingsSection.hosts || SettingsSection.local => (
                s.nativeRuntimeStatus,
                s.runtimeProgressPct,
                s.runtimeProgressMsg,
                s.runtimeProgressCanCancel,
                s.updateCheck,
                s.checkingUpdate,
                s.discoveredLanHosts,
                s.scanningLan,
                s.containerToolkits,
                s.useSystemProxy,
              ),
            SettingsSection.appearance => (
                s.isDark,
                s.accent,
                s.glassTier,
                s.glassOpticalStrength,
                s.hapticsEnabled,
                s.useAppleNativeUi,
                s.thermalGlassThrottled,
                s.thermalReliefLevel,
                s.chatFontSize,
                s.codeFontSize,
              ),
            SettingsSection.diagnostics => (
                s.activeHost,
                s.initialDomainsHydrated,
                s.liveCapabilities,
                s.dshNamespaces,
                s.recentErrors,
                s.nativeRuntimeStatus,
              ),
            // `AppAboutAndUpdateView` self-watches its own granular update/progress slice,
            // so watching it here would rebuild the entire settings detail shell at 8Hz during APK download!
            SettingsSection.about => null,
            _ => null,
          },
        ),
      ),
    );
    final state = ref.read(appProvider);
    final kernel = state.kernel;
    final kernelShortName = kernel.kernelShortName;
    final accountName = kernel.accountDisplayName;
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);

    if (hostDetailId != null &&
        (section == SettingsSection.hosts || section == SettingsSection.local)) {
      final host = state.hosts.where((h) => h.id == hostDetailId).firstOrNull;
      if (host != null) {
        return _HostDetailSection(
          host: host,
          isCurrent: host.id == state.activeHostId,
          onOpenWebUi: onOpenWebUi,
          onRemove: () {
            ctrl.removeRemoteHost(host.id);
            onHostRemoved();
          },
        );
      }
    }

    switch (section) {
      case SettingsSection.account:
        final signedIn = state.isAccountSignedIn;
        final acctState = state.accountSnapshot?['state'];
        final links = acctState is Map && acctState['links'] is Map
            ? acctState['links'] as Map
            : const <dynamic, dynamic>{};
        final profileLabel = state.accountDisplayName;
        final balanceDisplay = state.accountBalanceText;
        final configuredCreds = state.providerCredentials.where((p) => p.configured).length;
        final routableCount = state.routableProviders.length;

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            GrassBagNeutralGlassCard(
              borderRadius: 24,
              padding: const EdgeInsets.all(20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      CustomPaint(
                        foregroundPainter: state.glassTier == GrassBagGlassTier.solid
                            ? null
                            : GrassBagFresnelRimPainter(
                                isDark: t.isDark,
                                isCircle: true,
                                tinted: true,
                                accent: t.primaryHi,
                                frosted: state.glassTier == GrassBagGlassTier.frosted,
                                strokeWidth: 0.95,
                              ),
                        child: Container(
                          width: 52,
                          height: 52,
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.topCenter,
                              end: Alignment.bottomCenter,
                              colors: [t.primaryHi, t.primary],
                            ),
                            shape: BoxShape.circle,
                            border: state.glassTier == GrassBagGlassTier.solid
                                ? Border.all(
                                    color: t.isDark
                                        ? Colors.white.withValues(alpha: 0.16)
                                        : Colors.black.withValues(alpha: 0.08),
                                    width: 0.85,
                                  )
                                : null,
                          ),
                          alignment: Alignment.center,
                          child: Text(
                            kernel.accountBadgeLabel,
                            style: TextStyle(
                              fontWeight: FontWeight.w700,
                              fontSize: 17,
                              color: t.onPrimary,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    kernel.accountSectionTitle,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 17,
                                      fontWeight: FontWeight.w600,
                                      letterSpacing: -0.3,
                                      color: t.text,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 7),
                                _SmallPill(
                                  label: signedIn ? '已登录' : '未登录',
                                  bg: signedIn ? t.okSoft : t.fill1,
                                  fg: signedIn ? t.ok : t.text2,
                                ),
                              ],
                            ),
                            const SizedBox(height: 3),
                            Text(
                              profileLabel,
                              style: TextStyle(fontSize: 12, color: t.text2),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  GrassBagFresnelGlassSurface(
                    borderRadius: 16,
                    innerWell: true,
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text('官方账号余额', style: TextStyle(fontSize: 11.5, color: t.text3)),
                              const SizedBox(height: 2),
                              Text(
                                balanceDisplay.isNotEmpty
                                    ? balanceDisplay
                                    : (signedIn ? '--' : '未登录'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 19,
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: -0.4,
                                  fontFeatures: const [FontFeature.tabularFigures()],
                                  color: t.text,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.end,
                            children: [
                              Text('可用模型渠道', style: TextStyle(fontSize: 11.5, color: t.text3)),
                              const SizedBox(height: 2),
                              Text(
                                '$routableCount 个可用渠道 · $configuredCreds 个密钥',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                  fontFeatures: const [FontFeature.tabularFigures()],
                                  color: routableCount > 0 ? t.ok : t.text2,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (state.accountSigningIn && !signedIn) ...[
                    const SizedBox(height: 10),
                    GrassBagFresnelGlassSurface(
                      borderRadius: 14,
                      innerWell: true,
                      tintColor: t.primarySoft,
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                      child: Row(
                        children: [
                          GrassBagActivityIndicator(radius: 7, color: t.primary),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              '正在等待 $accountName 授权完成，授权后自动同步余额与模型…',
                              style: TextStyle(fontSize: 12, color: t.primary, fontWeight: FontWeight.w500),
                            ),
                          ),
                          GrassBagSpringTap(
                            enablePointerGlow: false,
                            haptic: true,
                            onTap: ctrl.cancelDeepSeekSignIn,
                            child: GrassBagFresnelGlassSurface(
                              isPill: true,
                              innerWell: true,
                              interactive: true,
                              tintColor: t.errSoft,
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                              child: Text(
                                '取消',
                                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.err),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: signedIn
                            ? GrassBagSecondaryGlassButton(
                                label: '退出官方账号',
                                icon: CupertinoIcons.square_arrow_right,
                                tier: state.glassTier,
                                insideGlass: true,
                                destructive: true,
                                onTap: () async {
                                  final ok = await showGrassBagConfirmDialog(
                                    context,
                                    title: '退出 $accountName 官方账号？',
                                    message: '退出后当前主机的官方模型渠道将暂时不可用，需重新授权登录。',
                                    confirmLabel: '确认退出',
                                    isDestructive: true,
                                  );
                                  if (ok) unawaited(ctrl.signOutDeepSeekAccount());
                                },
                              )
                            : GrassBagPrimaryGlassButton(
                                label: state.accountSigningIn ? '重新打开授权页' : '登录 $accountName 账号',
                                icon: CupertinoIcons.person_crop_circle_badge_checkmark,
                                tier: state.glassTier,
                                insideGlass: true,
                                onTap: () => unawaited(launchDeepSeekSignInFlow(context, ref)),
                              ),
                      ),
                      const SizedBox(width: 8),
                      GrassBagSecondaryGlassButton(
                        label: '刷新',
                        icon: CupertinoIcons.refresh,
                        tier: state.glassTier,
                        insideGlass: true,
                        onTap: () {
                          if (!state.isDshConnected) {
                            ctrl.showToast('当前未连接主机，无法刷新账号与渠道状态', tone: ToastTone.warn);
                            return;
                          }
                          unawaited(ctrl.refreshAccount());
                        },
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 18),
            _SettingsNeutralGroupCard(
              header: '渠道与同步',
              dividerIndent: 58,
              children: [
                GrassBagListTile(
                  leading: GrassBagFrostedIconBadge(
                    icon: CupertinoIcons.lock_fill,
                    accent: t.isDark ? const Color(0xFF63B4E4) : const Color(0xFF236185),
                    size: 32,
                    iconSize: 15,
                  ),
                  title: const Text('外部渠道与 API 密钥'),
                  trailing: Text(
                    '$configuredCreds / ${state.providerCredentials.length} 已配置',
                    style: TextStyle(fontSize: 12.5, color: t.text3),
                  ),
                  showChevron: true,
                  onTap: () {
                    if (onOpenSection != null) {
                      onOpenSection!(SettingsSection.model);
                    } else {
                      showProviderCredentialsSheet(context, ref);
                    }
                  },
                ),
                if (links['usageUrl'] is String)
                  GrassBagListTile(
                    leading: GrassBagFrostedIconBadge(
                      icon: CupertinoIcons.chart_bar_fill,
                      accent: t.isDark ? const Color(0xFF4AC885) : t.ok,
                      size: 32,
                      iconSize: 15,
                    ),
                    title: Text('$accountName 平台用量与充值'),
                    trailing: Text(
                      '打开平台',
                      style: TextStyle(fontSize: 12.5, color: t.text3),
                    ),
                    showChevron: true,
                    onTap: () async {
                      final u = links['usageUrl'].toString().trim();
                      final parsed = Uri.tryParse(u);
                      if (parsed == null || (parsed.scheme != 'http' && parsed.scheme != 'https')) {
                        ctrl.showToast('平台地址格式无效', tone: ToastTone.warn);
                        return;
                      }
                      if (GrassBagNativeBridge.instance.hasNativeChannel) {
                        final ok = await GrassBagNativeBridge.instance.openExternalUrl(parsed.toString());
                        if (!ok) ctrl.showToast('平台地址：$u', tone: ToastTone.info);
                      } else if (!openUrlInNewTab(parsed.toString())) {
                        await Clipboard.setData(ClipboardData(text: parsed.toString()));
                        ctrl.showToast('已复制平台地址：$u', tone: ToastTone.info);
                      }
                    },
                  ),
                GrassBagListTile(
                  leading: GrassBagFrostedIconBadge(
                    icon: CupertinoIcons.cloud_fill,
                    accent: t.isDark ? const Color(0xFF7FA3F2) : const Color(0xFF425EA8),
                    size: 32,
                    iconSize: 15,
                  ),
                  title: const Text('客户端偏好与主机清单同步'),
                  trailing: Text('导出 / 导入', style: TextStyle(fontSize: 12.5, color: t.text3)),
                  showChevron: true,
                  onTap: () => showConfigSyncSheet(context, ref),
                ),
              ],
            ),
          ],
        );

      case SettingsSection.general:
        return const DshGeneralSettingsView();

      case SettingsSection.model:
        return DshModelConfigView(
          onOpenHostSettings:
              onOpenSection != null ? () => onOpenSection!(SettingsSection.hosts) : null,
        );

      case SettingsSection.webSearch:
        final webManifest = state.dshSettingsSections
            .where((s) => s.id == 'web-search')
            .firstOrNull;
        return DshWebSearchSettingsView(namespaces: webManifest?.namespaces ?? const []);

      case SettingsSection.agentRuntime:
        final rtManifest = state.dshSettingsSections
            .where((s) => s.id == 'agent-runtime')
            .firstOrNull;
        return DshAgentRuntimeSettingsView(namespaces: rtManifest?.namespaces ?? const []);

      case SettingsSection.mcp:
        return const DshMcpSettingsView();

      case SettingsSection.appearance:
        final tierHint = switch (state.glassTier) {
          GrassBagGlassTier.liquid => '光学折射与高光',
          GrassBagGlassTier.frosted => '轻量毛玻璃',
          GrassBagGlassTier.solid => '纯色实底，最省电',
        };
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Interactive Live Liquid Glass Studio Diorama:
            // Unified Impeller SDF metaball glass stage + live tier & optical strength studio!
            _InteractiveGlassDiorama(
              accent: state.accent,
              glassTier: state.glassTier,
              opticalStrength: state.glassOpticalStrength,
              isDark: state.isDark,
              tierHint: tierHint,
              onSelectTier: ctrl.setGlassTier,
              onCycleAccent: () {
                final vals = GrassBagAccent.values;
                final nextIdx = (vals.indexOf(state.accent) + 1) % vals.length;
                ctrl.setAccent(vals[nextIdx]);
              },
              onToggleDark: () => ctrl.setDark(!state.isDark),
              onOpticalStrengthChanged: ctrl.setGlassOpticalStrength,
              onOpticalStrengthChangeEnd: (v) =>
                  ctrl.setGlassOpticalStrength(v, persistImmediately: true),
            ),
            const SizedBox(height: 18),
            _SettingsNeutralGroupCard(
              header: '色彩与触感',
              footer: state.effectiveThermalReliefLevel >= 3
                  ? '设备过热，已临时切换为纯色模式，降温后自动恢复。'
                  : (state.effectiveThermalReliefLevel >= 2
                      ? '设备发热，已临时切换为轻磨砂模式，降温后自动恢复。'
                      : (state.effectiveThermalReliefLevel >= 1
                          ? '省电或温热模式：已限制至 60Hz。'
                          : null)),
              children: [
                GrassBagListTile(
                  leading: GrassBagFrostedIconBadge(
                    icon: state.isDark
                        ? CupertinoIcons.moon_stars_fill
                        : CupertinoIcons.sun_max_fill,
                    accent: state.isDark ? const Color(0xFF8A97EE) : const Color(0xFFD98618),
                    size: 32,
                    iconSize: 16,
                  ),
                  title: const Text('深色模式'),
                  trailing: GrassBagGlassSwitch(
                    value: state.isDark,
                    tier: state.glassTier,
                    onChanged: ctrl.setDark,
                  ),
                ),
                GrassBagListTile(
                  leading: GrassBagFrostedIconBadge(
                    icon: CupertinoIcons.hand_draw_fill,
                    accent: t.primary,
                    size: 32,
                    iconSize: 16,
                  ),
                  title: const Text('触感反馈'),
                  trailing: GrassBagGlassSwitch(
                    value: state.hapticsEnabled,
                    tier: state.glassTier,
                    onChanged: ctrl.setHapticsEnabled,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 18),
            _SettingsNeutralGroupCard(
              header: '字号',
              children: [
                GrassBagListTile(
                  leading: GrassBagFrostedIconBadge(
                    icon: CupertinoIcons.textformat_size,
                    accent: t.primary,
                    size: 32,
                    iconSize: 16,
                  ),
                  title: const Text('对话正文字号'),
                  subtitle: Text(
                    state.chatFontSize == 14
                        ? '14 pt（标准默认）'
                        : '${state.chatFontSize} pt',
                  ),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      GrassBagSecondaryGlassButton(
                        label: 'A-',
                        height: 30,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        tier: state.glassTier,
                        insideGlass: true,
                        enabled: state.chatFontSize > 12,
                        onTap: state.chatFontSize > 12
                            ? () => unawaited(
                                  ctrl.setUiThemeFontSizes(fontSize: state.chatFontSize - 1),
                                )
                            : null,
                      ),
                      const SizedBox(width: 6),
                      GrassBagSecondaryGlassButton(
                        label: 'A+',
                        height: 30,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        tier: state.glassTier,
                        insideGlass: true,
                        enabled: state.chatFontSize < 20,
                        onTap: state.chatFontSize < 20
                            ? () => unawaited(
                                  ctrl.setUiThemeFontSizes(fontSize: state.chatFontSize + 1),
                                )
                            : null,
                      ),
                    ],
                  ),
                ),
                GrassBagListTile(
                  leading: GrassBagFrostedIconBadge(
                    icon: CupertinoIcons.chevron_left_slash_chevron_right,
                    accent: t.dusk,
                    size: 32,
                    iconSize: 15.5,
                  ),
                  title: const Text('代码块与差异字号'),
                  subtitle: Text(
                    state.codeFontSize == 12
                        ? '12 pt（标准默认）'
                        : '${state.codeFontSize} pt',
                  ),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      GrassBagSecondaryGlassButton(
                        label: 'A-',
                        height: 30,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        tier: state.glassTier,
                        insideGlass: true,
                        enabled: state.codeFontSize > 10,
                        onTap: state.codeFontSize > 10
                            ? () => unawaited(
                                  ctrl.setUiThemeFontSizes(codeFontSize: state.codeFontSize - 1),
                                )
                            : null,
                      ),
                      const SizedBox(width: 6),
                      GrassBagSecondaryGlassButton(
                        label: 'A+',
                        height: 30,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        tier: state.glassTier,
                        insideGlass: true,
                        enabled: state.codeFontSize < 16,
                        onTap: state.codeFontSize < 16
                            ? () => unawaited(
                                  ctrl.setUiThemeFontSizes(codeFontSize: state.codeFontSize + 1),
                                )
                            : null,
                      ),
                    ],
                  ),
                ),
                GrassBagSmoothDisclosure(
                  expanded: state.chatFontSize != 14 || state.codeFontSize != 12,
                  fade: false,
                  child: (state.chatFontSize == 14 && state.codeFontSize == 12)
                      ? const SizedBox.shrink()
                      : GrassBagListTile(
                          leading: GrassBagFrostedIconBadge(
                            icon: CupertinoIcons.arrow_counterclockwise,
                            accent: t.text2,
                            size: 32,
                            iconSize: 15,
                          ),
                          title: Text(
                            '恢复默认字号',
                            style: TextStyle(color: t.primary, fontWeight: FontWeight.w600),
                          ),
                          onTap: () => unawaited(
                            ctrl.setUiThemeFontSizes(fontSize: 14, codeFontSize: 12),
                          ),
                        ),
                ),
              ],
            ),
            const SizedBox(height: 18),
            Padding(
              padding: const EdgeInsets.only(left: 12, bottom: 8),
              child: Text(
                '主题色',
                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: t.text3),
              ),
            ),
            GrassBagNeutralGlassCard(
              borderRadius: 22,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
              child: Column(
                children: [
                  for (var row = 0; row < 2; row++) ...[
                    if (row > 0) const SizedBox(height: 8),
                    Row(
                      children: [
                        for (var col = 0; col < 3; col++) ...[
                          if (col > 0) const SizedBox(width: 8),
                          () {
                            final acc = GrassBagAccent.values[row * 3 + col];
                            final selected = state.accent == acc;
                            final swatch = acc.swatchFor(t.isDark);
                            final accT = GrassBagTokens.resolve(
                              acc,
                              t.isDark ? Brightness.dark : Brightness.light,
                            );
                            final swatchTier = resolveAmbientGlassTier(context);
                            final swatchSolid = swatchTier == GrassBagGlassTier.solid;
                            final swatchFrosted = swatchTier == GrassBagGlassTier.frosted;
                            final swatchLiquid = swatchTier == GrassBagGlassTier.liquid;
                            final swatchHighContrast =
                                MediaQuery.maybeHighContrastOf(context) ?? false;
                            final swatchUseSolidRim = swatchSolid || swatchHighContrast;
                            return Expanded(
                              child: GrassBagSpringTap(
                                onTap: () => ctrl.setAccent(acc),
                                pressedScale: 0.94,
                                enablePointerGlow: false,
                                haptic: true,
                                child: CustomPaint(
                                  foregroundPainter: selected
                                      ? GrassBagFresnelRimPainter(
                                          isDark: t.isDark,
                                          borderRadius: 14,
                                          accent: accT.primary,
                                          tinted: true,
                                          paintTopSheen: false,
                                          strokeWidth: 0.9,
                                        )
                                      : null,
                                  child: AnimatedContainer(
                                    duration: GrassBagMotion.duration(
                                      context,
                                      const Duration(milliseconds: 200),
                                    ),
                                    curve: Curves.easeOutCubic,
                                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
                                    decoration: ShapeDecoration(
                                      color: selected
                                          ? accT.primary.withValues(alpha: t.isDark ? 0.22 : 0.12)
                                          : accT.primary.withValues(alpha: 0.0),
                                      shape: RoundedSuperellipseBorder(
                                        borderRadius: BorderRadius.circular(14),
                                      ),
                                    ),
                                    child: Row(
                                      mainAxisAlignment: MainAxisAlignment.center,
                                      children: [
                                        CustomPaint(
                                          key: ValueKey('settings-theme-swatch-rim-${acc.name}'),
                                          foregroundPainter: swatchUseSolidRim
                                              ? null
                                              : GrassBagFresnelRimPainter(
                                                  isDark: t.isDark,
                                                  isCircle: true,
                                                  tinted: selected,
                                                  accent: swatch,
                                                  frosted: swatchFrosted,
                                                  paintTopSheen: false,
                                                  strokeWidth: selected
                                                      ? (swatchLiquid ? 1.05 : 1.15)
                                                      : (swatchLiquid ? 0.7 : 0.8),
                                                ),
                                          child: AnimatedContainer(
                                            key: ValueKey('settings-theme-swatch-dot-${acc.name}'),
                                            duration: GrassBagMotion.duration(
                                              context,
                                              const Duration(milliseconds: 200),
                                            ),
                                            curve: Curves.easeOutCubic,
                                            width: 22,
                                            height: 22,
                                            decoration: BoxDecoration(
                                              color: swatch,
                                              shape: BoxShape.circle,
                                              border: swatchUseSolidRim
                                                  ? Border.all(
                                                      color: selected
                                                          ? (swatchHighContrast
                                                              ? (t.isDark
                                                                  ? Colors.white
                                                                  : const Color(0xFF0E1117))
                                                              : (t.isDark
                                                                  ? Colors.white.withValues(alpha: 0.82)
                                                                  : Colors.black.withValues(alpha: 0.34)))
                                                          : (swatchHighContrast
                                                              ? (t.isDark
                                                                  ? Colors.white.withValues(alpha: 0.42)
                                                                  : Colors.black.withValues(alpha: 0.28))
                                                              : (t.isDark
                                                                  ? Colors.white.withValues(alpha: 0.22)
                                                                  : Colors.black.withValues(alpha: 0.14))),
                                                      width: swatchHighContrast
                                                          ? (selected ? 1.85 : 1.0)
                                                          : (selected ? 1.6 : 0.75),
                                                    )
                                                  : null,
                                            ),
                                          child: AnimatedSwitcher(
                                            duration: GrassBagMotion.duration(
                                              context,
                                              const Duration(milliseconds: 170),
                                            ),
                                            switchInCurve: Curves.easeOutBack,
                                            switchOutCurve: Curves.easeInCubic,
                                            transitionBuilder: (child, anim) => FadeTransition(
                                              opacity: anim,
                                              child: ScaleTransition(
                                                scale: Tween<double>(begin: 0.65, end: 1.0)
                                                    .animate(anim),
                                                child: child,
                                              ),
                                            ),
                                            child: selected
                                                ? Icon(
                                                    CupertinoIcons.checkmark_alt,
                                                    key: const ValueKey('sw-chk'),
                                                    size: 12,
                                                    color: swatch.computeLuminance() > 0.38
                                                        ? const Color(0xFF0E1117)
                                                        : Colors.white,
                                                  )
                                                : const SizedBox.shrink(key: ValueKey('sw-none')),
                                          ),
                                        ),
                                      ),
                                        const SizedBox(width: 7),
                                        Flexible(
                                          child: AnimatedDefaultTextStyle(
                                            duration: GrassBagMotion.duration(
                                              context,
                                              const Duration(milliseconds: 180),
                                            ),
                                            curve: Curves.easeOutCubic,
                                            style: DefaultTextStyle.of(context).style.copyWith(
                                              fontSize: 13,
                                              fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                                              color: selected ? accT.primary : t.text,
                                            ),
                                            child: Text(
                                              acc.label,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            );
                          }(),
                        ],
                      ],
                    ),
                  ],
                ],
              ),
            ),
            if (GrassBagAppleNativeUi.isApplePlatform) ...[
              const SizedBox(height: 16),
              _SettingsNeutralGroupCard(
                header: 'Apple 原生界面',
                footer: '开启后，设置、表单与支持的页面优先使用系统原生组件。',
                children: [
                  GrassBagListTile(
                    leading: GrassBagFrostedIconBadge(
                      icon: CupertinoIcons.sparkles,
                      accent: t.primary,
                      size: 34,
                      iconSize: 17,
                    ),
                    title: const Text('使用 Apple 原生组件'),
                    subtitle: Text(
                      GrassBagAppleNativeUi.isMacOs
                          ? 'SwiftUI 与 AppKit 控件'
                          : 'SwiftUI 与 UIKit 控件',
                    ),
                    trailing: GrassBagGlassSwitch(
                      value: state.useAppleNativeUi,
                      tier: state.glassTier,
                      onChanged: ctrl.setUseAppleNativeUi,
                    ),
                  ),
                ],
              ),
            ],
          ],
        );

      case SettingsSection.hosts:
        final local = state.localHost;
        final rt = state.nativeRuntimeStatus;
        final isAndroidLocal = !kIsWeb && GrassBagNativeBridge.instance.supportsMobileContainer;
        final isDeploying = isAndroidLocal &&
            state.runtimeProgressPct > 0 &&
            state.runtimeProgressPct < 100;
        final remotes = state.hosts.where((h) => !h.isLocal).toList();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            GrassBagGroupedSection(
              header: GrassBagAppleNativeUi.isMacOs
                  ? '本机 Mac 引擎'
                  : '本机环境',
              footer: isAndroidLocal
                  ? (rt.hasBundledRuntimePayloads
                      ? '点进详情管理引擎、备份与日志。'
                      : '支持断点续传，可在详情切换下载源。')
                  : (GrassBagAppleNativeUi.isMacOs
                      ? '自动连接本机 ${kernel.desktopCoreLabel} 或 ${kernel.cliWebCommand}。'
                      : null),
              dividerIndent: 62,
              children: [
                GrassBagListTile(
                  onTap: () => onSelectHostDetail(local.id),
                  leading: GrassBagSquircleIcon(
                    icon: isAndroidLocal
                        ? CupertinoIcons.device_phone_portrait
                        : CupertinoIcons.desktopcomputer,
                    color: state.hostIsHealthy(local)
                        ? t.ok
                        : (state.hostHasError(local) ? t.err : t.primary),
                    size: 36,
                    iconSize: 18,
                    filled: state.hostIsHealthy(local),
                  ),
                  title: Row(
                    children: [
                      Flexible(
                        child: Text(
                          local.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontWeight: FontWeight.w600, color: t.text),
                        ),
                      ),
                      const SizedBox(width: 6),
                      _SmallPill(
                        label: state.hostStatusBadge(local),
                        bg: state.hostIsHealthy(local)
                            ? t.okSoft
                            : (state.hostHasError(local) ? t.errSoft : t.primarySoft),
                        fg: state.hostIsHealthy(local)
                            ? t.ok
                            : (state.hostHasError(local) ? t.err : t.primary),
                      ),
                      if (state.activeHostId == local.id) ...[
                        const SizedBox(width: 5),
                        _SmallPill(label: '当前', bg: t.fill1, fg: t.text2),
                      ],
                    ],
                  ),
                  subtitle: Text(
                    isAndroidLocal || GrassBagAppleNativeUi.isMacOs
                        ? state.hostStatusLabel(local)
                        : '$kernelShortName v${local.dshVersion} · ${local.containerVersion}',
                  ),
                  trailing: state.activeHostId == local.id
                      ? null
                      : GrassBagSecondaryGlassButton(
                          label: '切换',
                          height: 29,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          tier: state.glassTier,
                          insideGlass: true,
                          accentForeground: true,
                          onTap: () => unawaited(ctrl.switchHost(local.id, awaitConnect: true)),
                        ),
                  showChevron: true,
                ),
                // The detail page owns A/B upgrade progress and controls.
                // Do not show bootstrap controls during its brief engine restart.
                if (isAndroidLocal &&
                    !state.runtimeProgressStage.startsWith('upgrade_') &&
                    (!rt.initialized || !rt.engineRunning))
                  Padding(
                    padding: const EdgeInsets.fromLTRB(14, 4, 14, 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (isDeploying) ...[
                          GrassBagThreeStageStepper(
                            steps: kLocalContainerInitSteps,
                            activeIndex: localContainerInitStepIndex(
                              stage: state.runtimeProgressStage,
                              progress: state.runtimeProgressPct,
                              engineStarting: rt.engineState == 'starting',
                            ),
                            compact: true,
                          ),
                          const SizedBox(height: 10),
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  state.runtimeProgressMsg.isNotEmpty
                                      ? state.runtimeProgressMsg
                                      : '正在初始化本机 Linux 容器…',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontSize: 12, color: t.text2),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Text(
                                '${state.runtimeProgressPct}%',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  fontFeatures: const [FontFeature.tabularFigures()],
                                  color: t.primary,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 6),
                          GrassBagProgressBar(
                            value: (state.runtimeProgressPct / 100.0).clamp(0.0, 1.0),
                            height: 5,
                            trackColor: t.fill2,
                            color: t.primary,
                          ),
                          const SizedBox(height: 8),
                        ],
                        Row(
                          children: [
                            Expanded(
                              child: GrassBagPrimaryGlassButton(
                                label: !rt.initialized
                                    ? (isDeploying
                                        ? (state.runtimeProgressCanCancel
                                            ? '正在下载 ${state.runtimeProgressPct}%…'
                                            : '正在部署 ${state.runtimeProgressPct}%…')
                                        : (!rt.hasBundledRuntimePayloads
                                            ? (rt.cachedRuntimePendingVerification
                                                ? '校验部署'
                                                : rt.hasPartialDownload ? '继续下载' : '下载并部署')
                                            : '部署并启动'))
                                    : (rt.engineState == 'starting' ? '正在启动…' : '启动引擎'),
                                icon: !rt.initialized && !rt.hasBundledRuntimePayloads && !rt.cachedRuntimePendingVerification
                                    ? CupertinoIcons.cloud_download_fill
                                    : CupertinoIcons.bolt_fill,
                                height: 38,
                                tier: state.glassTier,
                                insideGlass: true,
                                enabled: !isDeploying && rt.engineState != 'starting',
                                onTap: (isDeploying || rt.engineState == 'starting')
                                    ? null
                                    : () => !rt.initialized
                                        ? triggerLocalRuntimeBootstrapWithGuard(context, ref)
                                        : ctrl.restartLocalEngine(),
                              ),
                            ),
                            const SizedBox(width: 8),
                            if (isDeploying && state.runtimeProgressCanCancel)
                              GrassBagSecondaryGlassButton(
                                label: '暂停',
                                height: 38,
                                padding: const EdgeInsets.symmetric(horizontal: 12),
                                tier: state.glassTier,
                                insideGlass: true,
                                onTap: () => unawaited(ctrl.cancelLocalRuntimeBootstrap()),
                              )
                            else
                              GrassBagSecondaryGlassButton(
                                label: '详细管理',
                                height: 38,
                                padding: const EdgeInsets.symmetric(horizontal: 12),
                                tier: state.glassTier,
                                insideGlass: true,
                                onTap: () => onSelectHostDetail(local.id),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 18),
            if (remotes.isNotEmpty) ...[
              GrassBagGroupedSection(
                header: '远程主机（免插件直连或管理凭证）',
                dividerIndent: 62,
                children: [
                  for (final remote in remotes)
                    GrassBagListTile(
                      onTap: () => onSelectHostDetail(remote.id),
                      leading: GrassBagSquircleIcon(
                        icon: CupertinoIcons.desktopcomputer,
                        color: remote.isConnectedUsable
                            ? t.ok
                            : (remote.lastErrorCode == 'needs_auth' ||
                                    remote.lastErrorCode == 'html_proxy'
                                ? t.warn
                                : t.err),
                        size: 36,
                        iconSize: 18,
                      ),
                      title: Row(
                        children: [
                          Flexible(
                            child: Text(
                              remote.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontWeight: FontWeight.w600, color: t.text),
                            ),
                          ),
                          const SizedBox(width: 6),
                          _SmallPill(
                            label: state.hostStatusBadge(remote),
                            bg: remote.isConnectedUsable
                                ? t.okSoft
                                : (remote.lastErrorCode == 'needs_auth' ||
                                        remote.lastErrorCode == 'html_proxy'
                                    ? t.warnSoft
                                    : t.errSoft),
                            fg: remote.isConnectedUsable
                                ? t.ok
                                : (remote.lastErrorCode == 'needs_auth' ||
                                        remote.lastErrorCode == 'html_proxy'
                                    ? t.warn
                                    : t.err),
                          ),
                            if (remote.isInsecurePublicHttp) ...[
                              const SizedBox(width: 5),
                              _SmallPill(label: '明文HTTP', bg: t.errSoft, fg: t.err),
                            ],
                            if (state.activeHostId == remote.id) ...[
                              const SizedBox(width: 5),
                              _SmallPill(label: '当前', bg: t.fill1, fg: t.text2),
                            ],
                          ],
                        ),
                        subtitle: Text(
                          '${remote.address} · ${state.hostStatusLabel(remote)}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontFamily: 'monospace', fontSize: 11.5, color: t.text3),
                        ),
                        trailing: state.activeHostId == remote.id
                            ? null
                            : GrassBagSecondaryGlassButton(
                                label: '切换',
                                height: 29,
                                padding: const EdgeInsets.symmetric(horizontal: 10),
                                tier: state.glassTier,
                                insideGlass: true,
                                accentForeground: true,
                                onTap: () => unawaited(ctrl.switchHost(remote.id, awaitConnect: true)),
                              ),
                        showChevron: true,
                    ),
                ],
              ),
              const SizedBox(height: 18),
            ],
            Padding(
              padding: const EdgeInsets.only(left: 14, bottom: 8),
              child: Text('连接电脑', style: TextStyle(fontSize: 12, color: t.text3)),
            ),
            RemoteHostConnectCard(
              connectImmediately: true,
              showHeader: false,
              initiallyShowGuide: false,
              onConnectedHost: (added) {
                if (added.isConnectedUsable && Navigator.of(context).canPop()) {
                  Navigator.of(context).popUntil((r) => r.isFirst);
                  return;
                }
                onSelectHostDetail(added.id);
              },
            ),
          ],
        );

      case SettingsSection.local:
        return _HostDetailSection(
          host: state.localHost,
          isCurrent: state.activeHostId == 'local',
          onOpenWebUi: onOpenWebUi,
          onRemove: () {},
        );

      case SettingsSection.permissions:
        return const PermissionsCenterView();

      case SettingsSection.phone:
        return PhoneControlView(
          onOpenModelSettings: onOpenSection != null
              ? () => onOpenSection!(SettingsSection.model)
              : null,
        );

      case SettingsSection.plugins:
        final plugManifest = state.dshSettingsSections
            .where((s) => s.id == 'plugins')
            .firstOrNull;
        return DshPluginsSettingsView(
          thirdPartyNamespaces: plugManifest?.namespaces ?? const [],
        );

      case SettingsSection.diagnostics:
        final phase = state.connectionPhase;
        final busy = phase == ConnectionPhase.connecting ||
            phase == ConnectionPhase.reconnecting ||
            phase == ConnectionPhase.bootstrapping;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _ConnectionSummary(state: state),
            if (!busy && (!state.isDshConnected || state.liveCapabilities == null)) ...[
              const SizedBox(height: 12),
              GrassBagSecondaryGlassButton(
                label: '重新连接并刷新诊断',
                icon: CupertinoIcons.refresh,
                tier: state.glassTier,
                insideGlass: true,
                accentForeground: true,
                onTap: () => unawaited(ctrl.probeAndRefreshHost(state.activeHostId)),
              ),
            ],
            if (state.recentErrors.isNotEmpty) ...[
              const SizedBox(height: 14),
              RecentErrorsDiagnosticsCard(
                errors: state.recentErrors,
                onClear: () {
                  ctrl.clearRecentErrors();
                  ctrl.showToast('已清空错误告警记录', tone: ToastTone.info);
                },
              ),
            ],
            const SizedBox(height: 14),
            _SettingsNeutralGroupCard(
              header: '高级诊断工具',
              dividerIndent: 56,
              children: [
                GrassBagListTile(
                  key: const ValueKey('copy-diagnostics-report-tile'),
                  leading: GrassBagFrostedIconBadge(
                    icon: CupertinoIcons.doc_on_clipboard,
                    accent: t.ok,
                    size: 32,
                    iconSize: 15,
                  ),
                  title: const Text('复制脱敏诊断报告'),
                  subtitle: const Text('汇总环境、连接与日志摘要，自动擦除凭据'),
                  trailing: _SmallPill(label: '复制', bg: t.fill1, fg: t.primary),
                  onTap: () => unawaited(_copyRedactedDiagnosticsReport(state, ctrl)),
                ),
                GrassBagListTile(
                  leading: GrassBagFrostedIconBadge(
                    icon: CupertinoIcons.chart_bar_alt_fill,
                    accent: t.primary,
                    size: 32,
                    iconSize: 15,
                  ),
                  title: const Text('SDUI 诊断与扩展'),
                  subtitle: Text(state.activeHost.directMode
                      ? '需安装连接助手后可用'
                      : '查看主机探针与动态扩展视图'),
                  showChevron: true,
                  onTap: () => Navigator.of(context).push(
                    GrassBagAdaptivePageRoute<void>(
                      builder: (_) => const SduiExtensionsPage(initialViewId: 'host-diagnostics'),
                    ),
                  ),
                ),
                GrassBagListTile(
                  leading: GrassBagFrostedIconBadge(
                    icon: CupertinoIcons.slider_horizontal_3,
                    accent: t.text2,
                    size: 32,
                    iconSize: 15,
                  ),
                  title: Text(kernel.rawSettingsSectionTitle),
                  subtitle: Text('${state.effectiveDshNamespaces.length} 组命名空间'),
                  showChevron: true,
                  onTap: () => showAllRawNamespacesSheet(context, ref),
                ),
              ],
            ),
            // Native engine logs and bundled Ubuntu version belong to this
            // Android installation, never to a paired or direct host.
            if (state.activeHost.isLocal && GrassBagNativeBridge.instance.supportsMobileContainer) ...[
              const SizedBox(height: 14),
              const _EngineLogsConsole(showSummaryWhenEmpty: true, maxLines: 12),
            ],
          ],
        );

      case SettingsSection.about:
        return const AppAboutAndUpdateView();

      case SettingsSection.webui:
        return Center(
          child: GrassBagPrimaryGlassButton(
            label: '打开官方网页版',
            icon: CupertinoIcons.globe,
            tier: state.glassTier,
            insideGlass: true,
            onTap: onOpenWebUi,
          ),
        );
    }
  }
}

Future<void> _copyRedactedDiagnosticsReport(
  GrassBagAppState state,
  GrassBagController ctrl,
) async {
  final report = DiagnosticsReportBuilder.generate(state);
  await Clipboard.setData(ClipboardData(text: report));
  ctrl.showToast('已复制脱敏诊断报告', tone: ToastTone.ok);
}

/// Connection and capability discovery are independent. The direct adapter
/// synthesizes a manifest (including an endpoint count), so never present it
/// as a scan of a paired computer, nor show old caps as current while offline.
class _ConnectionSummary extends StatelessWidget {
  const _ConnectionSummary({required this.state});
  final GrassBagAppState state;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final host = state.activeHost;
    final connected = state.isDshConnected;
    final caps = connected ? state.liveCapabilities : null;
    final report = HostCapabilityReport(state);
    final direct = report.direct;
    final phase = state.connectionPhase;
    final title = switch (phase) {
      ConnectionPhase.connected => connected ? '已连接' : '待核实',
      ConnectionPhase.disconnected => '未连接',
      ConnectionPhase.connecting => '连接中',
      ConnectionPhase.reconnecting => '重连中',
      ConnectionPhase.bootstrapping => '准备中',
      ConnectionPhase.needsAuth => '待授权',
      ConnectionPhase.error => '连接失败',
    };
    final status = switch (phase) {
      ConnectionPhase.connected when !connected => '主机状态尚未同步，暂时无法确认连接。',
      ConnectionPhase.connected when direct => '直连模式不支持桥接扩展面板。',
      ConnectionPhase.connected when report.domains.isEmpty => '尚未收到主机能力清单。',
      ConnectionPhase.connected when caps?.domains['sdui']?.ok == false =>
        '主机报告扩展面板不可用。',
      ConnectionPhase.connected => '已收到主机能力清单。',
      ConnectionPhase.reconnecting => '正在恢复连接，暂不显示上次的接口信息。',
      ConnectionPhase.connecting => '正在连接主机，完成后会更新这里。',
      ConnectionPhase.bootstrapping => '正在准备运行环境。',
      ConnectionPhase.disconnected => '连接主机后可查看接口与配置模块。',
      ConnectionPhase.needsAuth => '请先在主机设置中完成授权。',
      ConnectionPhase.error => switch (host.lastErrorCode) {
          'needs_auth' || 'html_proxy' => '请先在主机设置中完成授权。',
          'tls_cert' => '无法验证主机证书，请核对连接地址。',
          _ => '请检查主机和网络后重试。',
        },
    };
    final mode = host.isLocal
        ? state.kernel.formatLocalHostTitle()
        : (direct ? '远程直连' : '远程主机');
    final name = host.isLocal ? mode : '$mode · ${host.name}';
    final isConnecting = phase == ConnectionPhase.connecting ||
        phase == ConnectionPhase.reconnecting ||
        phase == ConnectionPhase.bootstrapping;
    final (Color tone, Color pillBg) = switch (phase) {
      ConnectionPhase.connected when connected && direct => (t.primary, t.primarySoft),
      ConnectionPhase.connected when connected => (t.ok, t.okSoft),
      ConnectionPhase.connecting ||
      ConnectionPhase.reconnecting ||
      ConnectionPhase.bootstrapping =>
        (t.primary, t.primarySoft),
      ConnectionPhase.error => (t.err, t.errSoft),
      _ => (t.warn, t.warnSoft),
    };
    final rawVer = caps?.dshVersion.trim() ?? '';
    final versionDisplay =
        rawVer.isNotEmpty && rawVer != 'unknown' ? 'v$rawVer' : '—';
    final modulesDisplay = state.initialDomainsHydrated
        ? '${state.effectiveDshNamespaces.length}'
        : '—';

    return GrassBagCard(
      key: const ValueKey('connection-summary'),
      borderRadius: 22,
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(
                child: Text(
                  name,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    letterSpacing: -0.25,
                    color: t.text,
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Container(
                key: const ValueKey('connection-summary-status-pill'),
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: ShapeDecoration(
                  color: pillBg,
                  shape: StadiumBorder(
                    side: BorderSide(
                      color: tone.withValues(alpha: t.isDark ? 0.28 : 0.18),
                      width: 0.5,
                    ),
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    GrassBagStatusDot(
                      size: 6.5,
                      color: tone,
                      pulsing: isConnecting,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      title,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: tone,
                        height: 1.1,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(status, style: TextStyle(fontSize: 13, height: 1.45, color: t.text2)),
          if (caps != null && !direct) ...[
            const SizedBox(height: 12),
            Row(
              key: const ValueKey('connection-summary-kpi-grid'),
              children: [
                Expanded(
                  child: _SummaryKpiTile(
                    key: const ValueKey('connection-summary-kpi-version'),
                    value: versionDisplay,
                    label: '运行版本',
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _SummaryKpiTile(
                    key: const ValueKey('connection-summary-kpi-endpoints'),
                    value: '${caps.endpointsCount}',
                    label: '主机接口',
                    compatText: '主机接口  ${caps.endpointsCount}',
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _SummaryKpiTile(
                    key: const ValueKey('connection-summary-kpi-modules'),
                    value: modulesDisplay,
                    label: '配置模块',
                  ),
                ),
              ],
            ),
          ],
          if (connected) ...[
            const SizedBox(height: 12),
            Align(
              alignment: Alignment.centerLeft,
              child: GrassBagSecondaryGlassButton(
                label: report.navigationLabel,
                icon: CupertinoIcons.info_circle,
                tier: state.glassTier,
                insideGlass: true,
                onTap: () => unawaited(openHostCapabilityDetails(context, host.id)),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _SummaryKpiTile extends StatelessWidget {
  const _SummaryKpiTile({
    super.key,
    required this.value,
    required this.label,
    this.compatText,
  });

  final String value;
  final String label;
  final String? compatText;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
      decoration: ShapeDecoration(
        color: t.isDark
            ? Colors.white.withValues(alpha: 0.045)
            : const Color(0x0A122436),
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(13),
          side: BorderSide(color: t.sep, width: 0.5),
        ),
      ),
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: Text(
                  value,
                  maxLines: 1,
                  style: TextStyle(
                    fontSize: 16.5,
                    fontWeight: FontWeight.w600,
                    letterSpacing: -0.35,
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: t.text,
                    height: 1.2,
                  ),
                ),
              ),
              const SizedBox(height: 3),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w500,
                  color: t.text3,
                  height: 1.2,
                ),
              ),
            ],
          ),
          if (compatText != null)
            ExcludeSemantics(
              child: SizedBox(
                width: 0,
                height: 0,
                child: Text(
                  compatText!,
                  maxLines: 1,
                  overflow: TextOverflow.clip,
                  style: const TextStyle(fontSize: 1, color: Colors.transparent),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Smooth spring-animated Pad/Desktop settings sidebar slot supporting instant
/// Authentic Full-Height Flush Apple iPadOS Settings Split-View Sidebar:
/// - Edge-to-edge full height (top, left, bottom flush to screen edges), subtle translucent
///   surface tint, single `0.5px` right hairline divider, ZERO floating border & ZERO drop shadow!
/// - Top-left standard circular Liquid Glass Back button `<` right beside `'设置'` title,
///   aligned to the exact same `headerTopOffset` baseline as the right detail pane!
class _SettingsFlushSidebar extends StatelessWidget {
  const _SettingsFlushSidebar({
    required this.tier,
    required this.metrics,
    required this.searchCtrl,
    required this.queryNotifier,
    required this.onBack,
    required this.onQueryChanged,
    required this.child,
  });

  final GrassBagGlassTier tier;
  final GbViewportMetrics metrics;
  final TextEditingController searchCtrl;
  final ValueListenable<String> queryNotifier;
  final VoidCallback onBack;
  final ValueChanged<String> onQueryChanged;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final reduceTransparency = GlassAccessibilityData.of(context).reduceTransparency ||
        tier == GrassBagGlassTier.solid ||
        highContrast;
    final viewPad = MediaQuery.viewPaddingOf(context);
    final macBarH = metrics.isMacOs ? metrics.macTitlebarHeight : 0.0;
    final headerTopPad = math.max(0.0, metrics.headerTopOffset - macBarH);

    final Color flushBg = reduceTransparency
        ? t.sidebarDocked
        : (t.isDark
            ? const Color(0xFF0E1624).withValues(alpha: 0.56)
            : Colors.white.withValues(alpha: 0.54));
    final dividerColor = GrassBagPageTransitionsBuilder.flushSidebarDividerColor(
      t.isDark,
      highContrast: highContrast,
    );

    return DecoratedBox(
      key: const ValueKey('settings-flush-sidebar'),
      decoration: BoxDecoration(
        color: flushBg,
        border: Border(
          right: BorderSide(
            color: dividerColor,
            width: highContrast ? 1.0 : 0.5,
          ),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (metrics.isMacOs && macBarH > 0) GbMacTitlebarStrip(height: macBarH),
          // Standard Apple circular Liquid Glass Back button `<` + Settings title on the
          // exact same `headerTopOffset` vertical baseline as the right detail pane!
          Padding(
            padding: EdgeInsets.fromLTRB(
              12.0 + viewPad.left,
              headerTopPad,
              12.0,
              10.0,
            ),
            child: SizedBox(
              height: 44,
              child: GrassBagGlassBarLayer(
                tier: tier,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    GrassBagGlassCircleButton(
                      key: const ValueKey('settings-pad-back-btn'),
                      icon: CupertinoIcons.chevron_back,
                      tooltip: '返回',
                      size: 40,
                      iconSize: 18.5,
                      tier: tier,
                      useOwnLayer: true,
                      onTap: onBack,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        '设置',
                        key: const ValueKey('settings-sidebar-large-title'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 22,
                          fontWeight: FontWeight.w700,
                          letterSpacing: -0.45,
                          height: 1.1,
                          color: t.text,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          // Clean native Apple iPadOS sidebar search field (13pt radius)
          Padding(
            padding: EdgeInsets.fromLTRB(
              GrassBagPageTransitionsBuilder.kPadSidebarInnerPadding + viewPad.left,
              0,
              GrassBagPageTransitionsBuilder.kPadSidebarInnerPadding,
              10,
            ),
            child: GrassBagFresnelGlassSurface(
              key: const ValueKey('settings-sidebar-search-surface'),
              isPill: false,
              borderRadius: GrassBagPageTransitionsBuilder.kPadSidebarInnerRadius,
              innerWell: true,
              height: 36,
              tintColor: t.isDark
                  ? Colors.white.withValues(alpha: 0.085)
                  : const Color(0x110E1E32),
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Row(
                children: [
                  Icon(
                    CupertinoIcons.search,
                    size: 14.5,
                    color: t.text2.withValues(alpha: 0.8),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: CupertinoTextField(
                      controller: searchCtrl,
                      placeholder: '搜索设置',
                      placeholderStyle: TextStyle(
                        fontSize: 13.8,
                        color: t.text3.withValues(alpha: 0.9),
                      ),
                      style: TextStyle(
                        fontSize: 13.8,
                        color: t.text,
                      ),
                      decoration: null,
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      onChanged: onQueryChanged,
                    ),
                  ),
                  ValueListenableBuilder<String>(
                    valueListenable: queryNotifier,
                    builder: (_, query, __) {
                      if (query.isEmpty) return const SizedBox.shrink();
                      return GestureDetector(
                        onTap: () {
                          searchCtrl.clear();
                          onQueryChanged('');
                        },
                        behavior: HitTestBehavior.opaque,
                        child: Padding(
                          padding: const EdgeInsets.only(left: 6),
                          child: Icon(
                            CupertinoIcons.xmark_circle_fill,
                            size: 15,
                            color: t.text3.withValues(alpha: 0.85),
                          ),
                        ),
                      );
                    },
                  ),
                ],
              ),
            ),
          ),
          Expanded(child: child),
        ],
      ),
    );
  }
}

/// Authentic Apple iPadOS HIG Settings sidebar row:
/// - `46pt` touch target height with crisp trackpad/mouse hover feedback;
/// - Vivid Apple Settings filled rounded-square icon (`29×29`, pure white glyph) for instant scanning;
/// - Unmistakable bold filled accent selection capsule (crisp white title & icon, zero dim blur,
///   zero awkward edge tick!).
/// Luminous Apple iPadOS HIG selection gradient (always guarantees crisp white
/// foreground ink in both Light and Dark modes across every GrassBag accent).
(Color, Color) _padSelectedAccentColors(GrassBagTokens t) {
  if (!t.isDark) return (t.primaryHi, t.primary);
  final hsl = HSLColor.fromColor(t.primary);
  final sat = math.max(hsl.saturation, 0.78);
  final start = hsl
      .withSaturation(sat)
      .withLightness(math.min(hsl.lightness, 0.48))
      .toColor();
  final end = hsl
      .withSaturation(math.max(sat, 0.82))
      .withLightness(math.min(hsl.lightness, 0.39))
      .toColor();
  return (start, end);
}

class _SettingsSplitNavRow extends StatefulWidget {
  const _SettingsSplitNavRow({
    required this.section,
    required this.selected,
    required this.icon,
    required this.iconColor,
    required this.title,
    required this.summary,
    required this.highlightSummary,
    required this.onTap,
  });

  final SettingsSection section;
  final bool selected;
  final IconData icon;
  final Color iconColor;
  final String title;
  final String summary;
  final bool highlightSummary;
  final VoidCallback onTap;

  @override
  State<_SettingsSplitNavRow> createState() => _SettingsSplitNavRowState();
}

class _SettingsSplitNavRowState extends State<_SettingsSplitNavRow> {
  bool _hovering = false;

  /// Vivid Apple iPadOS HIG system icon colors for instant visual recognition.
  Color _higIconColor(GrassBagTokens t) => switch (widget.section) {
        SettingsSection.hosts || SettingsSection.local => const Color(0xFF0A84FF),
        SettingsSection.general => const Color(0xFF3478F6),
        SettingsSection.model => const Color(0xFF5E5CE6),
        SettingsSection.webSearch => const Color(0xFF00A8B5),
        SettingsSection.agentRuntime => const Color(0xFF30B85A),
        SettingsSection.mcp => const Color(0xFFFF9500),
        SettingsSection.plugins => const Color(0xFFAF52DE),
        SettingsSection.appearance => const Color(0xFF5856D6),
        SettingsSection.permissions => const Color(0xFF28CD41),
        SettingsSection.phone => const Color(0xFF32ADE6),
        SettingsSection.diagnostics => const Color(0xFF007AFF),
        SettingsSection.about => const Color(0xFF636366),
        SettingsSection.webui => const Color(0xFF30B0C7),
        SettingsSection.account => t.primary,
      };

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final selected = widget.selected;
    final animDur = GrassBagMotion.duration(
      context,
      const Duration(milliseconds: 140),
    );
    final badgeColor = _higIconColor(t);
    final (selStart, selEnd) = _padSelectedAccentColors(t);
    final rowRadius = GrassBagPageTransitionsBuilder.kPadSidebarInnerRadius;
    const rowInnerPad = 7.5;
    const badgeRadius = GrassBagPageTransitionsBuilder.kPadSidebarIconRadius;

    final Color hoverBg = _hovering
        ? (t.isDark ? Colors.white.withValues(alpha: 0.08) : const Color(0x0E0E1E32))
        : Colors.transparent;

    final showAboutVersion =
        widget.section == SettingsSection.about && !widget.highlightSummary;
    final showExternalGlyph = widget.section == SettingsSection.webui;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 1.5),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovering = true),
        onExit: (_) {
          if (mounted) setState(() => _hovering = false);
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: AnimatedContainer(
            key: selected ? const ValueKey('settings-split-selected-rail') : null,
            duration: animDur,
            curve: Curves.easeOutCubic,
            constraints: const BoxConstraints(minHeight: 46),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: rowInnerPad),
            decoration: ShapeDecoration(
              gradient: selected
                  ? LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [selStart, selEnd],
                    )
                  : null,
              color: selected ? null : hoverBg,
              shape: RoundedSuperellipseBorder(
                borderRadius: BorderRadius.circular(rowRadius),
              ),
            ),
            child: Row(
              children: [
                // Iconic Apple Settings vivid rounded-square badge (concentric 26 -> 14 -> 8pt!)
                Container(
                  width: 29,
                  height: 29,
                  alignment: Alignment.center,
                  decoration: ShapeDecoration(
                    gradient: selected
                        ? null
                        : LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [
                              Color.lerp(badgeColor, Colors.white, 0.16)!,
                              badgeColor,
                            ],
                          ),
                    color: selected ? Colors.white.withValues(alpha: 0.22) : null,
                    shape: RoundedSuperellipseBorder(
                      borderRadius: BorderRadius.circular(badgeRadius),
                    ),
                  ),
                  child: Icon(
                    widget.icon,
                    size: 16,
                    color: Colors.white,
                  ),
                ),
                const SizedBox(width: 11),
                Expanded(
                  child: Text(
                    widget.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14.5,
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                      letterSpacing: -0.2,
                      color: selected ? Colors.white : t.text,
                    ),
                  ),
                ),
                if (widget.highlightSummary) ...[
                  const SizedBox(width: 8),
                  Container(
                    key: ValueKey('settings-split-alert-dot-${widget.section.name}'),
                    width: 7,
                    height: 7,
                    decoration: BoxDecoration(
                      color: selected ? Colors.white : t.warn,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 2),
                ] else if (showAboutVersion && widget.summary.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  Text(
                    widget.summary.split(' ').first,
                    maxLines: 1,
                    style: TextStyle(
                      fontSize: 12,
                      fontFeatures: const [FontFeature.tabularFigures()],
                      color: selected
                          ? Colors.white.withValues(alpha: 0.85)
                          : t.text3.withValues(alpha: 0.78),
                    ),
                  ),
                ] else if (showExternalGlyph) ...[
                  const SizedBox(width: 6),
                  Icon(
                    CupertinoIcons.arrow_up_right,
                    size: 13,
                    color: selected
                        ? Colors.white.withValues(alpha: 0.85)
                        : t.text3.withValues(alpha: 0.72),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Restrained Apple iPadOS 27 neutral translucent grouped platter for Settings detail
/// sections, powered by [GrassBagNeutralGlassCard] with zero heavy plastic outer frames.
class _SettingsNeutralGroupCard extends StatelessWidget {
  const _SettingsNeutralGroupCard({
    required this.children,
    this.header,
    this.footer,
    this.dividerIndent = 58.0,
  });

  final List<Widget> children;
  final String? header;
  final String? footer;
  final double dividerIndent;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final rows = <Widget>[];
    for (var i = 0; i < children.length; i++) {
      rows.add(children[i]);
      if (i < children.length - 1) {
        rows.add(
          Divider(
            height: 0.5,
            thickness: 0.5,
            indent: dividerIndent,
            endIndent: 16,
            color: t.isDark
                ? Colors.white.withValues(alpha: 0.065)
                : const Color(0x120E1E32),
          ),
        );
      }
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (header != null && header!.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 7),
            child: Text(
              header!,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                letterSpacing: 0.1,
                color: t.text3.withValues(alpha: 0.85),
              ),
            ),
          ),
        GrassBagNeutralGlassCard(
          borderRadius: 22,
          padding: const EdgeInsets.symmetric(vertical: 3),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: rows,
          ),
        ),
        if (footer != null && footer!.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 7, 14, 0),
            child: Text(
              footer!,
              style: TextStyle(
                fontSize: 11.5,
                height: 1.4,
                color: t.text3.withValues(alpha: 0.85),
              ),
            ),
          ),
      ],
    );
  }
}

/// Interactive Live Liquid Glass Studio Diorama:
/// - Tap the top-left glass pill to cycle theme accents with live swell & glow
/// - Tap the top-right sun/moon glass droplet to toggle Light / Dark mode live
/// - Drag the bottom refractive lens capsule across the caustic waves & prism rings
///   to experience real-time 120fps spherical refraction with elastic spring return!
class _InteractiveGlassDiorama extends StatefulWidget {
  const _InteractiveGlassDiorama({
    required this.accent,
    required this.glassTier,
    required this.opticalStrength,
    required this.isDark,
    required this.tierHint,
    required this.onSelectTier,
    required this.onCycleAccent,
    required this.onToggleDark,
    required this.onOpticalStrengthChanged,
    required this.onOpticalStrengthChangeEnd,
  });

  final GrassBagAccent accent;
  final GrassBagGlassTier glassTier;
  final double opticalStrength;
  final bool isDark;
  final String tierHint;
  final ValueChanged<GrassBagGlassTier> onSelectTier;
  final VoidCallback onCycleAccent;
  final VoidCallback onToggleDark;
  final ValueChanged<double> onOpticalStrengthChanged;
  final ValueChanged<double> onOpticalStrengthChangeEnd;

  @override
  State<_InteractiveGlassDiorama> createState() => _InteractiveGlassDioramaState();
}

class _InteractiveGlassDioramaState extends State<_InteractiveGlassDiorama>
    with TickerProviderStateMixin {
  late final SingleSpringController _dragX;
  late final SingleSpringController _dragY;
  late final SingleSpringController _pressLift;
  late final Listenable _dragMerged;
  double _rawDragX = 0.0;
  double _rawDragY = 0.0;
  bool _previewChatScene = false;
  double? _lastSliderVal;

  static double _rubberClamp(double v, double minSoft, double maxSoft) {
    if (v >= minSoft && v <= maxSoft) return v;
    final excess = v < minSoft ? (v - minSoft) : (v - maxSoft);
    final e2x = math.exp(2.0 * (excess / 28.0).clamp(-4.0, 4.0));
    final damp = 14.0 * ((e2x - 1.0) / (e2x + 1.0));
    return (v < minSoft ? minSoft : maxSoft) + damp;
  }

  @override
  void initState() {
    super.initState();
    final spring = GlassSpring.smooth(duration: const Duration(milliseconds: 280));
    _dragX = SingleSpringController(vsync: this, spring: spring, initialValue: 0.0);
    _dragY = SingleSpringController(vsync: this, spring: spring, initialValue: 0.0);
    _pressLift = SingleSpringController(
      vsync: this,
      spring: GlassSpring.smooth(duration: const Duration(milliseconds: 200)),
      initialValue: 0.0,
    );
    _dragMerged = Listenable.merge([_dragX, _dragY, _pressLift]);
  }

  @override
  void didUpdateWidget(covariant _InteractiveGlassDiorama oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.glassTier != widget.glassTier &&
        widget.glassTier == GrassBagGlassTier.solid) {
      _rawDragX = 0.0;
      _rawDragY = 0.0;
      _dragX.setValue(0.0);
      _dragY.setValue(0.0);
      _pressLift.setValue(0.0);
    }
  }

  @override
  void dispose() {
    _dragX.dispose();
    _dragY.dispose();
    _pressLift.dispose();
    super.dispose();
  }

  void _snapBack([Offset velocity = Offset.zero]) {
    _rawDragX = 0.0;
    _rawDragY = 0.0;
    if (mounted && MediaQuery.disableAnimationsOf(context)) {
      _dragX.setValue(0.0);
      _dragY.setValue(0.0);
      _pressLift.setValue(0.0);
      return;
    }
    _pressLift.animateTo(0.0);
    _dragX.animateTo(0.0, fromVelocity: velocity.dx * 0.25);
    _dragY.animateTo(0.0, fromVelocity: velocity.dy * 0.25);
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    // This demo creates a raw lens, bypassing the normal component routing.
    // Apply the same system/thermal overrides as the controls being previewed.
    final previewTier = GrassBagGlassConfig.useKyantLiquidEngine
        ? resolveEffectiveGlassTier(context, widget.glassTier)
        : widget.glassTier;
    final isSolid = previewTier == GrassBagGlassTier.solid;
    final isLiquid = previewTier == GrassBagGlassTier.liquid;
    final opticalStrength = widget.opticalStrength.clamp(0.0, 1.0);
    final opticalPct = (opticalStrength * 100).round();
    final isModified =
        (opticalStrength - GrassBagGlassConfig.defaultOpticalStrength).abs() >= 0.015;

    // Draggable Kyant0 continuous Lamé superellipse crystal prism lens capsule
    // driven directly by the global persisted `opticalStrength` setting (7-band corner dispersion!).
    final prismStyle = KyantLiquidGlassStyle.prismShowcase(
      t,
      previewTier,
      blurRadius: 0.0,
      refractionHeight: 14.0 + 10.0 * opticalStrength,
      refractionAmount: 20.0 + 26.0 * opticalStrength,
      chromaticAberration:
          opticalStrength <= 0.001 ? 0.0 : (0.20 + 0.90 * opticalStrength),
      reduceDispersion: GrassBagGlassConfig.shouldReduceKyantDispersion,
    );

    final draggableLensCard = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onHorizontalDragStart: isSolid
          ? null
          : (_) {
              HapticFeedback.selectionClick();
              _rawDragX = _dragX.value;
              _rawDragY = _dragY.value;
              if (!GrassBagMotion.reduceMotion(context)) {
                _pressLift.animateTo(1.0);
              }
            },
      onHorizontalDragUpdate: isSolid
          ? null
          : (d) {
              _rawDragX += d.delta.dx;
              _rawDragY += d.delta.dy;
              _dragX.setValue(_rubberClamp(_rawDragX, -36.0, 36.0));
              _dragY.setValue(_rubberClamp(_rawDragY, -56.0, 26.0));
            },
      onHorizontalDragEnd: isSolid ? null : (d) => _snapBack(d.velocity.pixelsPerSecond),
      onHorizontalDragCancel: isSolid ? null : _snapBack,
      onLongPressStart: isSolid
          ? null
          : (_) {
              HapticFeedback.selectionClick();
              _rawDragX = _dragX.value;
              _rawDragY = _dragY.value;
              if (!GrassBagMotion.reduceMotion(context)) {
                _pressLift.animateTo(1.0);
              }
            },
      onLongPressMoveUpdate: isSolid
          ? null
          : (d) {
              _rawDragX = d.offsetFromOrigin.dx;
              _rawDragY = d.offsetFromOrigin.dy;
              _dragX.setValue(_rubberClamp(_rawDragX, -36.0, 36.0));
              _dragY.setValue(_rubberClamp(_rawDragY, -56.0, 26.0));
            },
      onLongPressEnd: isSolid ? null : (d) => _snapBack(d.velocity.pixelsPerSecond),
      onLongPressCancel: isSolid ? null : _snapBack,
      child: ListenableBuilder(
        listenable: _dragMerged,
        child: isSolid
            ? GrassBagGlass(
                tier: widget.glassTier,
                borderRadius: 22,
                padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 12),
                child: Row(
                  children: [
                    GrassBagStatusDot(color: t.ok, size: 8, pulsing: false),
                    const SizedBox(width: 9),
                    Expanded(
                      child: Text(
                        widget.tierHint,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: t.text),
                      ),
                    ),
                  ],
                ),
              )
            : KyantLiquidGlass(
                borderRadius: BorderRadius.circular(22),
                style: prismStyle,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 12),
                  child: Row(
                    children: [
                      GrassBagStatusDot(color: t.ok, size: 8, pulsing: false),
                      const SizedBox(width: 9),
                      Expanded(
                        child: Text(
                          widget.tierHint,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: t.text,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Icon(
                        CupertinoIcons.move,
                        size: 13.5,
                        color: t.text2.withValues(alpha: 0.78),
                      ),
                    ],
                  ),
                ),
              ),
        builder: (_, child) {
          final dx = _dragX.value;
          final dy = _dragY.value;
          final lift = ((dx.abs() + dy.abs()) / 90.0).clamp(0.0, 1.0);
          final press = _pressLift.value.clamp(0.0, 1.2);
          return Transform.translate(
            offset: Offset(dx, dy),
            child: Transform.scale(
              scale: 1.0 + 0.028 * press + 0.028 * lift,
              child: child,
            ),
          );
        },
      ),
    );

    // Wrap ONLY the top pill Row inside GrassBagGlassBarLayer (`blendAmount: 0.0`) so sibling
    // 36dp buttons stay razor-crisp, while the draggable bottom prism lens owns its own
    // optical crystal layer (`AdaptiveGlass(useOwnLayer: true)`) with ZERO nested glass layers!
    final pills = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        GrassBagGlassBarLayer(
          tier: widget.glassTier,
          blendAmount: 0.0,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Flexible(
                child: Tooltip(
                  message: '轻点切换主题色',
                  child: GrassBagGlassPillButton(
                    tier: widget.glassTier,
                    height: 36,
                    useOwnLayer: false,
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    onTap: widget.onCycleAccent,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(CupertinoIcons.sparkles, size: 14, color: t.primary),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            '${widget.accent.label} · ${isSolid ? '纯色质感' : '${previewTier.label}玻璃'}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              letterSpacing: -0.15,
                              color: t.text,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  GrassBagGlassCircleButton(
                    tier: widget.glassTier,
                    size: 36,
                    iconSize: 15,
                    useOwnLayer: false,
                    icon: _previewChatScene
                        ? CupertinoIcons.sparkles
                        : CupertinoIcons.doc_text,
                    iconColor: t.text2,
                    tooltip: _previewChatScene ? '切回光学棱镜背景' : '预览对话与代码清晰度',
                    onTap: () => setState(() => _previewChatScene = !_previewChatScene),
                  ),
                  const SizedBox(width: 8),
                  GrassBagGlassCircleButton(
                    tier: widget.glassTier,
                    size: 36,
                    iconSize: 16,
                    useOwnLayer: false,
                    icon: widget.isDark
                        ? CupertinoIcons.moon_stars_fill
                        : CupertinoIcons.sun_max_fill,
                    iconColor: t.primary,
                    tooltip: widget.isDark ? '切换浅色' : '切换深色',
                    onTap: widget.onToggleDark,
                  ),
                ],
              ),
            ],
          ),
        ),
        draggableLensCard,
      ],
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        RepaintBoundary(
          child: CustomPaint(
            foregroundPainter: isSolid
                ? null
                : GrassBagFresnelRimPainter(
                    isDark: t.isDark,
                    borderRadius: 28,
                    accent: t.primaryHi,
                    paintTopSheen: false,
                  ),
            child: ClipRSuperellipse(
              borderRadius: BorderRadius.circular(28),
              child: SizedBox(
                height: 190,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    TweenAnimationBuilder<double>(
                      duration: GrassBagMotion.duration(
                        context,
                        const Duration(milliseconds: 220),
                      ),
                      curve: Curves.easeOutCubic,
                      tween: Tween<double>(end: widget.isDark ? 1.0 : 0.0),
                      builder: (_, darkProgress, __) => CustomPaint(
                        painter: _DioramaOpticsBackdropPainter(
                          darkProgress: darkProgress,
                          bgTop: t.bgTop,
                          bgSolid: t.bgSolid,
                          bgBottom: t.bgBottom,
                          primary: t.primary,
                          primaryHi: t.primaryHi,
                          dusk: t.dusk,
                          ok: t.ok,
                        ),
                      ),
                    ),
                    AnimatedOpacity(
                      opacity: _previewChatScene ? 1.0 : 0.0,
                      duration: GrassBagMotion.duration(
                        context,
                        const Duration(milliseconds: 200),
                      ),
                      child: IgnorePointer(
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(16, 56, 16, 14),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Align(
                                alignment: Alignment.centerRight,
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
                                  decoration: ShapeDecoration(
                                    color: t.userBubble,
                                    shape: RoundedSuperellipseBorder(
                                      borderRadius: BorderRadius.circular(14),
                                    ),
                                  ),
                                  child: Text(
                                    '请对比液态玻璃在代码与正文上的折射层次',
                                    style: TextStyle(fontSize: 11.5, color: t.text),
                                  ),
                                ),
                              ),
                              const SizedBox(height: 8),
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                                decoration: ShapeDecoration(
                                  color: t.codeBg,
                                  shape: RoundedSuperellipseBorder(
                                    borderRadius: BorderRadius.circular(12),
                                    side: BorderSide(color: t.sep, width: 0.5),
                                  ),
                                ),
                                child: Text(
                                  'const glass = LiquidGlassSettings(ior: 1.24, frost: 14);\n// 拖动下方胶囊即可实时检验边缘折射与融球效果',
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontFamily: 'monospace',
                                    fontSize: 10.8,
                                    height: 1.45,
                                    color: t.codeFg,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.all(14),
                      child: pills,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        const SizedBox(height: 14),
        // Glass Tier selector directly below Diorama so switching tiers never causes layout jump!
        GrassBagSegmentedControl(
          labels: [for (final tier in GrassBagGlassTier.values) tier.label],
          selectedIndex: GrassBagGlassTier.values.indexOf(widget.glassTier),
          tier: widget.glassTier,
          height: 42,
          onSelected: (idx) => widget.onSelectTier(GrassBagGlassTier.values[idx]),
        ),
        Padding(
          padding: const EdgeInsets.only(left: 12, right: 12, top: 6),
          child: AnimatedSize(
            duration: GrassBagMotion.duration(context, const Duration(milliseconds: 180)),
            curve: Curves.easeOutCubic,
            alignment: Alignment.topLeft,
            child: AnimatedSwitcher(
              duration: GrassBagMotion.duration(context, const Duration(milliseconds: 180)),
              switchInCurve: Curves.easeOutCubic,
              switchOutCurve: Curves.easeInCubic,
              layoutBuilder: (currentChild, previousChildren) => Stack(
                alignment: Alignment.topLeft,
                children: [
                  for (final prev in previousChildren)
                    Positioned(top: 0, left: 0, right: 0, child: prev),
                  if (currentChild != null) currentChild,
                ],
              ),
              child: Align(
                key: ValueKey(previewTier),
                alignment: Alignment.centerLeft,
                child: Text(
                  switch (previewTier) {
                    GrassBagGlassTier.liquid => GrassBagGlassConfig.useKyantLiquidEngine
                        ? '点上方图标可切换背景，对比文字与图片效果。'
                        : '光学折射与镜面高光，拖动棱镜可预览。',
                    GrassBagGlassTier.frosted => '轻量毛玻璃，兼顾流畅与通透。',
                    GrassBagGlassTier.solid => '纯色表面，零模糊开销，最省电。',
                  },
                  style: TextStyle(fontSize: 11.5, height: 1.4, color: t.text3),
                ),
              ),
            ),
          ),
        ),
        GrassBagSmoothDisclosure(
          expanded: isLiquid,
          // Never wrap live `GrassBagGlassSlider` in a fractional `OpacityLayer` during expand/collapse!
          fade: false,
          child: Padding(
            padding: const EdgeInsets.only(top: 12),
            child: GrassBagCard(
              borderRadius: 22,
              padding: const EdgeInsets.fromLTRB(15, 11, 15, 9),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 24),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            '折射与色散强度',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: t.text,
                            ),
                          ),
                        ),
                        if (isModified) ...[
                          const SizedBox(width: 8),
                          GrassBagSpringTap(
                            key: const ValueKey('glass-optical-strength-reset'),
                            borderRadius: 999,
                            onTap: () {
                              widget.onOpticalStrengthChangeEnd(
                                GrassBagGlassConfig.defaultOpticalStrength,
                              );
                            },
                            pressedScale: 0.94,
                            enablePointerGlow: false,
                            haptic: true,
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                              decoration: ShapeDecoration(
                                color: t.fill1,
                                shape: const StadiumBorder(),
                              ),
                              child: Text(
                                '恢复默认',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: GrassBagTokens.of(context).text2,
                                ),
                              ),
                            ),
                          ),
                        ],
                        const SizedBox(width: 8),
                        Text(
                          key: const ValueKey('glass-optical-strength-label'),
                          opticalPct == 0 ? '关闭' : '$opticalPct%',
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            fontFeatures: const [FontFeature.tabularFigures()],
                            color: t.primary,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 4),
                  GrassBagGlassSlider(
                    key: const ValueKey('glass-optical-strength-slider'),
                    value: opticalStrength,
                    min: 0.0,
                    max: 1.0,
                    tier: widget.glassTier,
                    onChanged: (v) {
                      final prev = _lastSliderVal;
                      if (prev != null) {
                        const def = GrassBagGlassConfig.defaultOpticalStrength;
                        if ((prev < def && v >= def) || (prev > def && v <= def)) {
                          GrassBagHaptics.selection();
                        }
                      }
                      _lastSliderVal = v;
                      widget.onOpticalStrengthChanged(v);
                    },
                    onChangeEnd: (v) {
                      _lastSliderVal = null;
                      widget.onOpticalStrengthChangeEnd(v);
                    },
                  ),
                  if (GrassBagGlassConfig.useKyantLiquidEngine && isLiquid)
                    const _AndroidGlassControls(),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// The original optical slider still controls refraction and dispersion.
class _AndroidGlassControls extends ConsumerWidget {
  const _AndroidGlassControls();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tokens = GrassBagTokens.of(context);
    final tuning = ref.watch(appProvider.select((s) => s.androidGlassTuning));
    final controller = ref.read(appProvider.notifier);

    Widget adjustment(String name, String label, double value,
        AndroidGlassTuning Function(AndroidGlassTuning, double) update) {
      void set(double next, {bool flush = false}) {
        // Read at gesture time so simultaneous drags cannot undo each other.
        final current = ref.read(appProvider).androidGlassTuning;
        controller.setAndroidGlassTuning(update(current, next), persistImmediately: flush);
      }

      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(label, style: TextStyle(
                  fontSize: 13, fontWeight: FontWeight.w600, color: tokens.text,
                )),
              ),
              Text(
                value == 0.5 ? '标准' : '${(value * 100).round()}%',
                key: ValueKey('glass-$name-label'),
                style: TextStyle(
                  fontSize: 12.5, fontWeight: FontWeight.w600,
                  fontFeatures: const [FontFeature.tabularFigures()], color: tokens.primary,
                ),
              ),
            ],
          ),
          Semantics(
            label: label,
            child: GrassBagGlassSlider(
              key: ValueKey('glass-$name-slider'),
              tier: GrassBagGlassTier.liquid,
              value: value,
              min: 0.0,
              max: 1.0,
              onChanged: set,
              onChangeEnd: (v) => set(v, flush: true),
            ),
          ),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GrassBagSegmentedControl(
          key: const ValueKey('glass-reference-profile'),
          labels: const ['参考 iOS 26', '参考 iOS 27'],
          selectedIndex: tuning.profile.index,
          onSelected: (i) => controller.setAndroidGlassTuning(
            tuning.copyWith(profile: AndroidGlassProfile.values[i]),
            persistImmediately: true,
          ),
          tier: GrassBagGlassTier.liquid,
        ),
        const SizedBox(height: 8),
        if (tuning.profile == AndroidGlassProfile.ios26) ...[
          GrassBagSegmentedControl(
            key: const ValueKey('glass-classic-tint'),
            labels: const ['通透', '着色'],
            selectedIndex: tuning.classicTinted ? 1 : 0,
            onSelected: (i) => controller.setAndroidGlassTuning(
              tuning.copyWith(classicTinted: i == 1),
              persistImmediately: true,
            ),
            tier: GrassBagGlassTier.liquid,
          ),
          const SizedBox(height: 8),
        ] else
          adjustment('tint', '玻璃着色', tuning.tint,
              (t, v) => t.copyWith(tint: v)),
        adjustment('diffusion', '背景柔化', tuning.diffusion,
            (t, v) => t.copyWith(diffusion: v)),
        adjustment('highlights', '边缘高光', tuning.highlights,
            (t, v) => t.copyWith(highlights: v)),
        Text(
          '0% 关闭中心柔化，调高淡化背景；图片预览不受影响。',
          style: TextStyle(fontSize: 11, color: tokens.text3, height: 1.4),
        ),
        if (tuning != AndroidGlassTuning.defaults)
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: TextButton(
              key: const ValueKey('glass-tuning-reset'),
              onPressed: () => controller.setAndroidGlassTuning(
                AndroidGlassTuning.defaults, persistImmediately: true,
              ),
              child: const Text('重置参考风格与材质'),
            ),
          ),
      ],
    );
  }
}

/// Smooth feathered optical stage painted behind the Appearance Studio Liquid Glass pills:
/// luminous organic caustic blobs + sweeping prism ribbons + razor-fine optical grid arcs
/// that bend visibly across the curved glass bevel without hard rectangle seams.
class _DioramaOpticsBackdropPainter extends CustomPainter {
  const _DioramaOpticsBackdropPainter({
    required this.darkProgress,
    required this.bgTop,
    required this.bgSolid,
    required this.bgBottom,
    required this.primary,
    required this.primaryHi,
    required this.dusk,
    required this.ok,
  });

  final double darkProgress;
  final Color bgTop;
  final Color bgSolid;
  final Color bgBottom;
  final Color primary;
  final Color primaryHi;
  final Color dusk;
  final Color ok;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final rect = Offset.zero & size;
    final d = darkProgress.clamp(0.0, 1.0);

    // 1. Deep tonal prism base — continuous lerp eliminates 2-stage Light/Dark flash!
    final lightC0 = Color.lerp(bgTop, Colors.white, 0.28)!;
    final lightC1 = Color.lerp(bgSolid, primaryHi, 0.24)!;
    final lightC2 = Color.lerp(bgBottom, dusk, 0.18)!;
    final darkC0 = Color.lerp(bgTop, primary, 0.28)!;
    final darkC1 = bgSolid;
    final darkC2 = Color.lerp(bgBottom, dusk, 0.28)!;
    canvas.drawRect(
      rect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            Color.lerp(lightC0, darkC0, d)!,
            Color.lerp(lightC1, darkC1, d)!,
            Color.lerp(lightC2, darkC2, d)!,
          ],
        ).createShader(rect),
    );

    // 2. Three rich organic caustic orbs placed directly behind the glass pill edges
    void drawOrb(Offset c, double r, Color col, double peakAlpha) {
      canvas.drawCircle(
        c,
        r,
        Paint()
          ..shader = RadialGradient(
            colors: [
              col.withValues(alpha: peakAlpha),
              col.withValues(alpha: peakAlpha * 0.36),
              Colors.transparent,
            ],
            stops: const [0.0, 0.50, 1.0],
          ).createShader(Rect.fromCircle(center: c, radius: r)),
      );
    }

    drawOrb(Offset(w * 0.16, h * 0.26), w * 0.36, primaryHi, 0.44 + 0.08 * d);
    drawOrb(Offset(w * 0.84, h * 0.30), w * 0.28, primary, 0.46 + 0.16 * d);
    drawOrb(Offset(w * 0.66, h * 0.84), w * 0.34, ok, 0.32 + 0.04 * d);
    drawOrb(Offset(w * 0.28, h * 0.86), w * 0.30, dusk, 0.30 + 0.10 * d);

    // 3. Sweeping luminous silk caustic wave (feathered vertical & horizontal gradient — zero hard edges!)
    final wavePath = Path()
      ..moveTo(-w * 0.05, h * 0.56)
      ..cubicTo(w * 0.26, h * 0.18, w * 0.62, h * 0.86, w * 1.05, h * 0.40)
      ..lineTo(w * 1.05, h * 0.66)
      ..cubicTo(w * 0.62, h * 1.05, w * 0.26, h * 0.42, -w * 0.05, h * 0.82)
      ..close();
    canvas.drawPath(
      wavePath,
      Paint()
        ..blendMode = d > 0.5 ? BlendMode.plus : BlendMode.srcOver
        ..shader = LinearGradient(
          begin: Alignment.centerLeft,
          end: Alignment.centerRight,
          colors: [
            Colors.transparent,
            primaryHi.withValues(alpha: 0.28 - 0.04 * d),
            Colors.white.withValues(alpha: 0.42 - 0.26 * d),
            ok.withValues(alpha: 0.22 - 0.02 * d),
            Colors.transparent,
          ],
          stops: const [0.0, 0.24, 0.52, 0.78, 1.0],
        ).createShader(rect),
    );

    // 4. Crisp Kyant-style optical refraction grid + concentric caustic rings
    // so curved 32pt glass bevels visibly bend lines without harsh diagonal bars.
    final gridPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.85
      ..color = Colors.white.withValues(alpha: 0.24 - 0.11 * d);
    const cols = 10;
    for (var i = 1; i < cols; i++) {
      final gx = w * (i / cols);
      canvas.drawLine(Offset(gx, h * 0.14), Offset(gx, h * 0.90), gridPaint);
    }
    for (var j = 1; j <= 3; j++) {
      final gy = h * (0.20 + j * 0.20);
      canvas.drawLine(Offset(w * 0.06, gy), Offset(w * 0.94, gy), gridPaint);
    }
    final arcPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.35
      ..color = Colors.white.withValues(alpha: 0.56 + (0.22 - 0.56) * d);
    canvas.drawCircle(Offset(w * 0.80, h * 0.30), 34, arcPaint);
    canvas.drawCircle(
      Offset(w * 0.80, h * 0.30),
      56,
      arcPaint..color = Colors.white.withValues(alpha: 0.36 + (0.14 - 0.36) * d),
    );
    canvas.drawCircle(
      Offset(w * 0.20, h * 0.80),
      46,
      arcPaint..color = primaryHi.withValues(alpha: 0.44 + (0.32 - 0.44) * d),
    );
  }

  @override
  bool shouldRepaint(covariant _DioramaOpticsBackdropPainter old) =>
      old.darkProgress != darkProgress ||
      old.bgTop != bgTop ||
      old.bgSolid != bgSolid ||
      old.bgBottom != bgBottom ||
      old.primary != primary ||
      old.primaryHi != primaryHi ||
      old.dusk != dusk ||
      old.ok != ok;
}

class _HostDetailSection extends ConsumerStatefulWidget {
  const _HostDetailSection({
    required this.host,
    required this.isCurrent,
    required this.onOpenWebUi,
    required this.onRemove,
  });

  final ManagedHost host;
  final bool isCurrent;
  final VoidCallback onOpenWebUi;
  final VoidCallback onRemove;

  @override
  ConsumerState<_HostDetailSection> createState() => _HostDetailSectionState();
}

class _HostDetailSectionState extends ConsumerState<_HostDetailSection> {
  bool _openingWebUi = false;
  bool _checkingLocalBridge = false;
  bool _confirmingRebuild = false;
  LocalBridgeReleaseCheck? _lastBridgeCheck;
  String? _lastBridgeCheckScope;

  String _bridgeCheckScope(NativeRuntimeStatus status) =>
      '${status.activeSlot}:${status.localBridgeState.name}:${status.localBridgeArchiveSha256}';

  Widget _runtimeCheckButton({
    required GrassBagGlassTier tier,
    required bool checking,
    required bool latest,
    required bool failed,
    required VoidCallback onCheck,
    String? alternateLabel,
  }) => GrassBagSecondaryGlassButton(
    label: alternateLabel ?? (checking
        ? '检查中…'
        : latest
            ? '已是最新'
            : failed ? '检查失败' : '检查更新'),
    height: 30,
    padding: const EdgeInsets.symmetric(horizontal: 11),
    tier: tier,
    insideGlass: true,
    enabled: !checking,
    accentForeground: !checking && !latest,
    onTap: checking ? null : onCheck,
  );

  Future<void> _checkLocalBridge() async {
    if (_checkingLocalBridge) return;
    setState(() => _checkingLocalBridge = true);
    final ctrl = ref.read(appProvider.notifier);
    final scope = _bridgeCheckScope(ref.read(appProvider).nativeRuntimeStatus);
    try {
      final result = await ctrl.checkLocalBridgeUpdate();
      if (!mounted || !widget.host.isLocal ||
          _bridgeCheckScope(ref.read(appProvider).nativeRuntimeStatus) != scope) {
        return;
      }
      setState(() {
        _lastBridgeCheck = result;
        _lastBridgeCheckScope = scope;
      });
      if (result.app != null) {
        ctrl.showToast(result.message, tone: ToastTone.info);
        await showAppUpdateSheet(context, ref);
      } else {
        ctrl.showToast(result.message, tone: result.error ? ToastTone.warn : ToastTone.info);
      }
    } finally {
      if (mounted) setState(() => _checkingLocalBridge = false);
    }
  }


  @override
  void initState() {
    super.initState();
    if (widget.host.isLocal && !kIsWeb && GrassBagNativeBridge.instance.isMacOsNative) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          unawaited(ref.read(appProvider.notifier).refreshMacDshCatalog());
        }
      });
    }
  }

  Future<void> _showMacEngineLogsSheet(GrassBagGlassTier tier) async {
    final ctrl = ref.read(appProvider.notifier);
    final kernel = ref.read(appProvider).kernel;
    final kernelShortName = kernel.kernelShortName;
    await ctrl.refreshEngineLogs(forceLocal: true);
    if (!mounted) return;
    await showGrassBagSheet<void>(
      context,
      title: '本机 $kernelShortName 核心日志',
      subtitle: 'GrassBag 托管的本机 ${kernel.desktopCoreLabel} / CLI 标准输出与诊断信息',
      icon: CupertinoIcons.doc_text_search,
      bodyBuilder: (sheetCtx) {
        final t = GrassBagTokens.of(sheetCtx);
        final logs = ref.read(appProvider).engineLogs;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Expanded(
                  child: GrassBagSecondaryGlassButton(
                    label: '复制全部日志',
                    icon: CupertinoIcons.doc_on_doc,
                    height: 36,
                    tier: tier,
                    onTap: () async {
                      await Clipboard.setData(ClipboardData(text: logs.join('\n')));
                      if (sheetCtx.mounted) Navigator.of(sheetCtx).pop();
                      ctrl.showToast('已复制本机引擎日志', tone: ToastTone.ok);
                    },
                  ),
                ),
                const SizedBox(width: 8),
                GrassBagSecondaryGlassButton(
                  label: '刷新',
                  icon: CupertinoIcons.refresh,
                  height: 36,
                  tier: tier,
                  onTap: () async {
                    await ctrl.refreshEngineLogs(forceLocal: true);
                    if (sheetCtx.mounted) Navigator.of(sheetCtx).pop();
                    if (mounted) unawaited(_showMacEngineLogsSheet(tier));
                  },
                ),
              ],
            ),
            const SizedBox(height: 10),
            GrassBagSheetSection(
              padding: const EdgeInsets.all(12),
              children: [
                if (logs.isEmpty)
                  Text(
                    '暂无日志输出。启动本机 $kernelShortName 核心后将实时记录在此处。',
                    style: TextStyle(fontSize: 12.5, color: t.text3),
                  )
                else
                  SelectableText(
                    logs.reversed.take(120).toList().reversed.join('\n'),
                    contextMenuBuilder: buildGrassBagEditableContextMenu,
                    style: TextStyle(
                      fontSize: 11.5,
                      height: 1.45,
                      fontFamily: 'SF Mono',
                      fontFamilyFallback: const ['Menlo', 'monospace'],
                      color: t.text,
                    ),
                  ),
              ],
            ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final host = widget.host;
    final isCurrent = widget.isCurrent;
    final onOpenWebUi = widget.onOpenWebUi;
    final onRemove = widget.onRemove;
    final ctrl = ref.read(appProvider.notifier);
    final tier = ref.watch(appProvider.select((s) => s.glassTier));
    final kernel = ref.watch(appProvider.select((s) => s.kernel));
    final kernelShortName = kernel.kernelShortName;
    final t = GrassBagTokens.of(context);

    if (host.isLocal) {
      ref.watch(
        appProvider.select(
          (s) => (
            nativeRuntimeStatus: s.nativeRuntimeStatus,
            nativeStatusHydrated: s.nativeStatusHydrated,
            macDshCatalog: s.macDshCatalog,
            updateCheck: s.updateCheck,
            checkingUpdate: s.checkingUpdate,
            connectionPhase: s.connectionPhase,
            dshNamespaces: s.dshNamespaces,
            runtimeProgressPct: s.runtimeProgressPct,
            runtimeProgressMsg: s.runtimeProgressMsg,
            runtimeProgressStage: s.runtimeProgressStage,
            coreUpdateBlocksContainerMaintenance: s.coreUpdateBlocksContainerMaintenance,
            runtimeProgressCanCancel: s.runtimeProgressCanCancel,
            containerToolkits: s.containerToolkits,
            useSystemProxy: s.useSystemProxy,
          ),
        ),
      );
      final appState = ref.read(appProvider);
      final rt = appState.nativeRuntimeStatus;
      final macCatalog = appState.macDshCatalog;
      final isAndroidOnlyLocal = !kIsWeb && GrassBagNativeBridge.instance.isAndroidNative;
      final isIosLocal = !kIsWeb && GrassBagNativeBridge.instance.isIosNative;
      final isIosLightweight = isIosLocal && rt.executorMode == 'nodemobile-only';
      final isAndroidLocal = !kIsWeb && GrassBagNativeBridge.instance.supportsMobileContainer;
      final isMacLocal = !kIsWeb && GrassBagNativeBridge.instance.isMacOsNative;
      final progressStage = appState.runtimeProgressStage;
      final coreUpdateRunning = isAndroidLocal && progressStage.startsWith('upgrade_');
      final coreUpdateStep = coreUpdateRunning ? localCoreUpdateStep(progressStage) : null;
      final containerMaintenanceBlocked =
          isAndroidLocal && appState.coreUpdateBlocksContainerMaintenance;
      final macConfiguredMode = (macCatalog['configuredMode']?.toString().trim().isNotEmpty == true)
          ? macCatalog['configuredMode'].toString().trim().toLowerCase()
          : (rt.configuredExecutorMode.isNotEmpty &&
                  const {'auto', 'desktop', 'cli', 'external'}.contains(rt.configuredExecutorMode)
              ? rt.configuredExecutorMode
              : 'auto');
      final macActiveCore = macCatalog['activeCore']?.toString().trim().isNotEmpty == true
          ? macCatalog['activeCore'].toString().trim()
          : (rt.executorMode == 'desktop' || rt.executorMode == 'cli' ? rt.executorMode : '');
      final macDesktopInfo = macCatalog['desktop'] is Map
          ? Map<String, dynamic>.from(macCatalog['desktop'] as Map)
          : const <String, dynamic>{};
      final macCliInfo = macCatalog['cli'] is Map
          ? Map<String, dynamic>.from(macCatalog['cli'] as Map)
          : const <String, dynamic>{};
      final macAnyHealthy = macCatalog['anyHealthy'] == true ||
          macDesktopInfo['healthy'] == true ||
          macCliInfo['healthy'] == true ||
          rt.initialized;
      final macCanInstallCli = macCatalog['canInstallCli'] == true;
      final macInstallingCli = macCatalog['installingCli'] == true;
      final isConnected = isCurrent && appState.connectionPhase == ConnectionPhase.connected;
      final macManagedRunning = isMacLocal &&
          (rt.engineRunning || (host.bridgeMode == 'managed' && isConnected));
      final macStarting = isMacLocal && rt.engineState == 'starting';

      // Until a slot exists, the fallback host version is not an installed
      // version. A retained slot after rebuilding Linux still has its own core.
      final awaitingInstall =
          isAndroidLocal && !rt.initialized && !rt.slotExtracted && !rt.engineRunning;
      // An unread/error status can default to no slot; only a verified idle
      // Android preinstall state should replace this otherwise valid action.
      final showInstallFirst = isAndroidOnlyLocal &&
          isCurrent &&
          appState.nativeStatusHydrated &&
          rt.slotAvailabilityKnown &&
          awaitingInstall &&
          !rt.canRollback &&
          !host.updatingDsh &&
          !rt.localSetupState.isBlocked &&
          rt.engineState == 'stopped' &&
          rt.engineError?.isNotEmpty != true &&
          !rt.bootstrapActive &&
          !coreUpdateRunning &&
          !appState.checkingUpdate &&
          !(appState.runtimeProgressPct > 0 && appState.runtimeProgressPct < 100);
      final installVersionLabel = rt.dshBootstrapVersion.isEmpty
          ? '随运行环境安装'
          : '部署时安装 v${rt.dshBootstrapVersion}';
      final cleanDshVer = awaitingInstall ? null : ManagedHost.sanitizeDshVersion(host.dshVersion);
      final cleanDshLatest = ManagedHost.sanitizeDshVersion(host.dshLatest);
      final dshHasNew = cleanDshVer != null &&
          cleanDshLatest != null &&
          cleanDshVer != cleanDshLatest;
      final updateCheck = isCurrent && !awaitingInstall ? appState.updateCheck : null;
      final engineLabel = isAndroidLocal
          ? switch (rt.engineState) {
              'running' => '本机 $kernelShortName 引擎运行中',
              'starting' => '本机 $kernelShortName 引擎启动中…',
              'error' => '本机引擎启动异常',
              _ => rt.initialized
                  ? '本机容器已就绪（点击启动）'
                  : (!rt.hasBundledRuntimePayloads
                      ? (rt.cachedRuntimePendingVerification
                          ? '本机运行环境待校验'
                          : rt.hasPartialDownload ? '本机运行环境待续传' : '本机运行环境尚未下载')
                      : '本机引擎未初始化'),
            }
          : (isMacLocal
              ? (macStarting
                  ? '本机 $kernelShortName 核心启动中…'
                  : (macManagedRunning
                      ? (macActiveCore == 'cli'
                          ? '本机 $kernelShortName 命令行核心运行中'
                          : '本机 ${kernel.desktopCoreLabel} 核心运行中')
                      : (isConnected
                          ? '已连接到本机 $kernelShortName 主机'
                          : (macConfiguredMode == 'external'
                              ? '等待连接外部本机 $kernelShortName'
                              : (macAnyHealthy
                                  ? '本机 $kernelShortName 核心已就绪'
                                  : '未安装本机 $kernelShortName 核心')))))
              : (isConnected ? '已连接到本机 $kernelShortName 主机' : '等待连接本机 $kernelShortName'));
      final setupInfo = rt.hasBundledRuntimePayloads
          ? '已内置安装包'
          : [
              rt.cachedRuntimePendingVerification ? '已缓存，校验失败可能重新下载' : rt.runtimeDownloadSummary,
              if (rt.isMeteredNetwork) '按流量计费',
            ].join(' · ');
      final engineSub = host.lastError != null && host.lastError!.isNotEmpty
          ? host.lastError!
          : (rt.engineError != null && rt.engineError!.isNotEmpty
              ? rt.engineError!
              : (macManagedRunning
                  ? '${cleanDshVer != null ? '$kernelShortName v$cleanDshVer' : kernelShortName} · GrassBag 零配置托管 · 无需单独启动 $kernelShortName'
                  : (isConnected || rt.engineRunning
                      ? '${cleanDshVer != null ? '$kernelShortName v$cleanDshVer' : kernelShortName} · ${appState.effectiveDshNamespaces.length} 组配置已同步'
                      : (isMacLocal && macAnyHealthy
                          ? '已就绪，点击右侧按钮由 GrassBag 直接拉起并直连'
                          : (awaitingInstall && setupInfo.isNotEmpty ? setupInfo : host.address)))));
      final safeContainerRaw = (!isAndroidLocal &&
              host.containerVersion.trim() == 'Ubuntu 24.04.5 · Node 24.22.3')
          ? ManagedHost.defaultLocalContainerEnv()
          : host.containerVersion;
      final containerDisplay = safeContainerRaw.contains('Node') || !isAndroidLocal
          ? safeContainerRaw
          : '$safeContainerRaw · ${host.containerNode}';
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          GrassBagCard(
            borderRadius: 24,
            padding: const EdgeInsets.all(16),
            child: Row(
              children: [
                GrassBagStatusDot(
                  size: 10,
                  color: (rt.engineRunning || (!isAndroidLocal && isConnected))
                      ? t.ok
                      : (rt.engineState == 'error' || host.lastError != null ? t.err : t.warn),
                  pulsing: rt.engineState == 'starting',
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(engineLabel, style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w600, color: t.text)),
                      Text(
                        engineSub,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: (host.lastError != null || rt.engineError != null) ? t.err : t.text3,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                () {
                  final isDeployingNow = isAndroidLocal &&
                      appState.runtimeProgressPct > 0 &&
                      appState.runtimeProgressPct < 100;
                  final isBusy = (isAndroidLocal &&
                          (rt.engineState == 'starting' || isDeployingNow)) ||
                      macStarting ||
                      macInstallingCli;
                  if (isDeployingNow && appState.runtimeProgressCanCancel) {
                    return GrassBagSecondaryGlassButton(
                      label: coreUpdateRunning ? '取消更新' : '暂停',
                      height: 34,
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      tier: tier,
                      insideGlass: true,
                      onTap: () => unawaited(ctrl.cancelLocalRuntimeBootstrap()),
                    );
                  }
                  if (isMacLocal) {
                    if (macManagedRunning && !isBusy) {
                      return Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          GrassBagSecondaryGlassButton(
                            label: '停止',
                            height: 34,
                            padding: const EdgeInsets.symmetric(horizontal: 12),
                            tier: tier,
                            insideGlass: true,
                            destructive: true,
                            onTap: () async {
                              final ok = await showGrassBagConfirmDialog(
                                context,
                                title: '停止本机 $kernelShortName 核心？',
                                message: '停止后本机对话与后台任务将中断，需要时可一键重新启动。',
                                confirmLabel: '停止核心',
                                isDestructive: true,
                              );
                              if (ok) unawaited(ctrl.stopLocalEngine());
                            },
                          ),
                          const SizedBox(width: 6),
                          GrassBagSecondaryGlassButton(
                            label: '重启',
                            height: 34,
                            padding: const EdgeInsets.symmetric(horizontal: 14),
                            tier: tier,
                            insideGlass: true,
                            onTap: () => unawaited(ctrl.restartLocalEngine()),
                          ),
                        ],
                      );
                    }
                    if (macConfiguredMode != 'external' && !macAnyHealthy && macCanInstallCli) {
                      return GrassBagPrimaryGlassButton(
                        label: macInstallingCli ? '安装中…' : '一键安装 CLI',
                        height: 34,
                        padding: const EdgeInsets.symmetric(horizontal: 14),
                        tier: tier,
                        insideGlass: true,
                        enabled: !isBusy,
                        onTap: isBusy ? null : () => unawaited(ctrl.installMacDshCliCore()),
                      );
                    }
                    if (macConfiguredMode != 'external' &&
                        host.lastErrorCode != 'needs_auth') {
                      return GrassBagSecondaryGlassButton(
                        label: macStarting
                            ? '启动中…'
                            : (isConnected ? '重连' : '启动核心'),
                        height: 34,
                        padding: const EdgeInsets.symmetric(horizontal: 14),
                        tier: tier,
                        insideGlass: true,
                        enabled: !isBusy,
                        accentForeground: !isConnected && !macStarting,
                        onTap: isBusy ? null : () => unawaited(ctrl.startLocalMacDshEngine()),
                      );
                    }
                  }
                  final primaryBtn = GrassBagSecondaryGlassButton(
                    label: isAndroidLocal
                        ? (!rt.initialized
                            ? (isDeployingNow
                                ? '${appState.runtimeProgressPct}%'
                                : (!rt.hasBundledRuntimePayloads
                                    ? (rt.cachedRuntimePendingVerification
                                        ? '校验部署'
                                        : rt.hasPartialDownload ? '继续下载' : '下载部署')
                                    : '一键部署'))
                            : (rt.engineRunning
                                ? '重启'
                                : (rt.engineState == 'starting' ? '启动中…' : '启动')))
                        : (isConnected ? '重连' : '扫描连接'),
                    height: 34,
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    tier: tier,
                    insideGlass: true,
                    enabled: !isBusy,
                    onTap: isBusy
                        ? null
                        : () => isAndroidLocal
                            ? (!rt.initialized
                                ? triggerLocalRuntimeBootstrapWithGuard(context, ref)
                                : ctrl.restartLocalEngine())
                            : ctrl.probeAndRefreshHost(host.id),
                  );
                  if (!isAndroidLocal && !isConnected && host.lastErrorCode == 'needs_auth') {
                    return Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        GrassBagSecondaryGlassButton(
                          label: '填写令牌',
                          height: 34,
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          tier: tier,
                          insideGlass: true,
                          accentForeground: true,
                          onTap: () => showRemoteHostAuthSheet(context, ref, host),
                        ),
                        const SizedBox(width: 6),
                        primaryBtn,
                      ],
                    );
                  }
                  if (isAndroidLocal && rt.engineRunning && !isBusy) {
                    return Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        GrassBagSecondaryGlassButton(
                          label: '停止',
                          height: 34,
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          tier: tier,
                          insideGlass: true,
                          destructive: true,
                          onTap: () async {
                            final ok = await showGrassBagConfirmDialog(
                              context,
                              title: '停止本机 $kernelShortName 引擎？',
                              message: '停止后当前本机对话、终端会话与后台任务将中断，需要时可一键重新启动。',
                              confirmLabel: '停止引擎',
                              isDestructive: true,
                            );
                            if (ok) unawaited(ctrl.stopLocalEngine());
                          },
                        ),
                        const SizedBox(width: 6),
                        primaryBtn,
                      ],
                    );
                  }
                  return primaryBtn;
                }(),
              ],
            ),
          ),
          if (isAndroidLocal &&
              appState.runtimeProgressPct > 0 &&
              appState.runtimeProgressPct < 100) ...[
            const SizedBox(height: 10),
            GrassBagCard(
              borderRadius: 16,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (coreUpdateStep != null) ...[
                    Text(
                      '更新核心 · 第 $coreUpdateStep / 4 步',
                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.primary),
                    ),
                    const SizedBox(height: 4),
                  ] else ...[
                    GrassBagThreeStageStepper(
                      steps: kLocalContainerInitSteps,
                      activeIndex: localContainerInitStepIndex(
                        stage: progressStage,
                        progress: appState.runtimeProgressPct,
                        engineStarting: rt.engineState == 'starting',
                      ),
                      compact: true,
                    ),
                    const SizedBox(height: 10),
                  ],
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          appState.runtimeProgressMsg.isNotEmpty
                              ? appState.runtimeProgressMsg
                              : '正在部署本机容器…',
                          maxLines: coreUpdateRunning ? 3 : 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12, color: t.text2),
                        ),
                      ),
                      if (!coreUpdateRunning) ...[
                        const SizedBox(width: 8),
                        Text(
                          '${appState.runtimeProgressPct}%',
                          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.primary),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 6),
                  GrassBagProgressBar(
                    value: coreUpdateRunning ? null : (appState.runtimeProgressPct / 100.0).clamp(0.0, 1.0),
                    height: 5,
                    trackColor: t.fill2,
                    color: t.primary,
                  ),
                ],
              ),
            ),
          ],
          if (!isCurrent) ...[
            const SizedBox(height: 12),
            GrassBagPrimaryGlassButton(
              label: '切换到本机对话',
              tier: tier,
              insideGlass: true,
              onTap: () => ctrl.switchHost('local'),
            ),
          ],
          const SizedBox(height: 18),
          GrassBagGroupedSection(
            header: '版本与更新',
            footer: updateCheck?.error != null && updateCheck!.error!.isNotEmpty
                ? '上次检测失败：${updateCheck.error}'
                : (updateCheck != null
                    ? 'npm 默认发布版：v${updateCheck.latestVersion}${updateCheck.nextVersion != null && updateCheck.nextVersion != updateCheck.latestVersion ? ' · 预览版：v${updateCheck.nextVersion}' : ''}'
                    : null),
            dividerIndent: 62,
            children: [
              GrassBagListTile(
                leading: GrassBagSquircleIcon(
                  icon: CupertinoIcons.sparkles,
                  color: dshHasNew ? t.warn : t.primary,
                  size: 34,
                  iconSize: 16,
                ),
                title: Text('$kernelShortName 引擎版本', style: TextStyle(fontWeight: FontWeight.w600, color: t.text)),
                subtitle: Text(
                  awaitingInstall
                      ? (showInstallFirst
                          ? '$installVersionLabel\n安装后可检查更新'
                          : installVersionLabel)
                      : cleanDshVer == null
                      ? (host.dshVersion == '未启动'
                          ? (isMacLocal
                              ? '本机 $kernelShortName 核心未启动（点击上方「启动核心」即可零配置直连）'
                              : '本机 $kernelShortName 未运行（启动 ${kernel.desktopCoreLabel} 或 ${kernel.cliWebCommand} 后可自动连接）')
                          : '等待连接后自动识别')
                      : (dshHasNew
                          ? '当前 v$cleanDshVer → 可更新至 v$cleanDshLatest'
                          : (!isAndroidLocal && host.helperVersion?.isNotEmpty == true
                              ? '当前 v$cleanDshVer · 连接助手 v${host.helperVersion}'
                              : '当前 v$cleanDshVer')),
                ),
                trailing: showInstallFirst
                    ? null
                    : dshHasNew
                    ? GrassBagPrimaryGlassButton(
                        label: host.updatingDsh ? '更新中…' : '更新 v${host.dshLatest}',
                        height: 32,
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        tier: tier,
                        insideGlass: true,
                        enabled: !host.updatingDsh,
                        onTap: host.updatingDsh
                            ? null
                            : () async {
                                final ok = await showGrassBagConfirmDialog(
                                  context,
                                  title: '更新本机 $kernelShortName 至 v${host.dshLatest}？',
                                  message: '更新过程将暂时停止并重启本机引擎，进行中的会话会被中断。确认现在更新吗？',
                                  confirmLabel: '开始更新',
                                  isDestructive: true,
                                );
                                if (ok) {
                                  unawaited(ctrl.upgradeLocalDsh());
                                }
                              },
                      )
                    : _runtimeCheckButton(
                        tier: tier,
                        checking: isCurrent && appState.checkingUpdate,
                        latest: isCurrent && updateCheck != null &&
                            !updateCheck.hasUpdate && updateCheck.error == null &&
                            cleanDshVer == updateCheck.currentVersion,
                        failed: isCurrent && updateCheck?.error?.isNotEmpty == true,
                        alternateLabel: isCurrent ? null : '切换后检测',
                        onCheck: !isCurrent
                            ? () => ctrl.showToast('请先切换到本机后再检查本机 $kernelShortName 更新', tone: ToastTone.info)
                            : () => unawaited(ctrl.checkForDshUpdates()),
                      ),
              ),
              if (isAndroidLocal)
                Builder(builder: (context) {
                  final result = _lastBridgeCheckScope == _bridgeCheckScope(rt)
                      ? _lastBridgeCheck : null;
                  final offer = result?.app;
                  final includesBridge = offer != null && appState.appUpdateInfo?.versionKey == offer.versionKey;
                  return GrassBagListTile(
                    leading: GrassBagSquircleIcon(
                      icon: CupertinoIcons.link,
                      color: t.primary,
                      size: 34,
                      iconSize: 16,
                    ),
                    title: const Text('gbridge 内置连接桥'),
                    subtitle: Text(rt.localBridgeIdentityLabel),
                    trailing: isAndroidOnlyLocal
                        ? _runtimeCheckButton(
                            tier: tier,
                            checking: _checkingLocalBridge,
                            latest: result?.sameBuild == true,
                            failed: result?.error == true,
                            alternateLabel: !_checkingLocalBridge && includesBridge ? '更新 App' : null,
                            onCheck: () {
                              if (includesBridge &&
                                  ref.read(appProvider).appUpdateInfo?.versionKey == offer.versionKey) {
                                unawaited(showAppUpdateSheet(context, ref));
                              } else {
                                unawaited(_checkLocalBridge());
                              }
                            },
                          )
                        : Text('已内置', style: TextStyle(fontSize: 12, color: t.ok)),
                  );
                }),
              if (isAndroidLocal && rt.canRollback && rt.dshPrevVersion.isNotEmpty)
                GrassBagListTile(
                  leading: GrassBagSquircleIcon(
                    icon: CupertinoIcons.arrow_counterclockwise,
                    color: t.text2,
                    size: 34,
                    iconSize: 16,
                  ),
                  title: Text('恢复到上一版本（v${rt.dshPrevVersion}）'),
                  subtitle: const Text('切回旧版，保留对话资料'),
                  onTap: () async {
                    final ok = await showGrassBagConfirmDialog(
                      context,
                      title: '恢复到 v${rt.dshPrevVersion}？',
                      message: '将重启引擎并切回上一版本，/root 资料与历史对话会保留。',
                      confirmLabel: '恢复',
                      isDestructive: true,
                    );
                    if (ok) unawaited(ctrl.revertLocalDsh());
                  },
                ),
              GrassBagListTile(
                leading: GrassBagSquircleIcon(
                  icon: CupertinoIcons.cube_box_fill,
                  color: t.isDark ? const Color(0xFF7FA3F2) : const Color(0xFF425EA8),
                  size: 34,
                  iconSize: 16,
                ),
                title: Text(
                  isIosLightweight
                      ? '本机轻量运行环境'
                      : (isAndroidLocal ? 'Linux 容器环境' : '宿主机运行环境'),
                  style: TextStyle(fontWeight: FontWeight.w600, color: t.text),
                ),
                subtitle: Text(containerDisplay),
                trailing: () {
                  final isBusy = isAndroidLocal && localContainerIsInitializing(
                    engineStarting: rt.engineState == 'starting',
                    stage: progressStage,
                    progress: appState.runtimeProgressPct,
                  );
                  final isRestartingCore = coreUpdateRunning &&
                      progressStage == 'upgrade_switch' && rt.engineState == 'starting';
                  final isOk = isAndroidLocal ? rt.engineRunning : isConnected;
                  final macHostDetected = isMacLocal &&
                      containerDisplay.startsWith('macOS ') &&
                      !containerDisplay.contains('检测中');
                  final isErr = isAndroidLocal
                      ? (rt.engineState == 'error' || host.lastError != null)
                      : (!macHostDetected && host.lastError != null);
                  final label = isRestartingCore
                      ? '启动中'
                      : isBusy
                          ? '初始化中'
                          : isOk
                              ? '运行中'
                              : macHostDetected
                                  ? '本机就绪'
                                  : isErr
                                      ? '异常'
                                      : (isAndroidLocal
                                          ? (rt.initialized ? '已就绪' : '未部署')
                                          : (containerDisplay.contains('检测中') ? '检测中' : '未连接'));
                  final color = isBusy || isRestartingCore
                      ? t.primary
                      : isOk
                          ? t.ok
                          : macHostDetected
                              ? t.primary
                              : isErr
                                  ? t.err
                                  : (containerDisplay.contains('检测中') ? t.text3 : t.warn);
                  return Text(label, style: TextStyle(fontSize: 12, color: color));
                }(),
              ),
            ],
          ),
          if (isMacLocal) ...[
            const SizedBox(height: 16),
            GrassBagGroupedSection(
              header: '本机 $kernelShortName 托管',
              footer: '自动托管本机 $kernelShortName 并注入连接桥，无需手动启动或填令牌。',
              dividerIndent: 62,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(
                        '核心启动策略',
                        style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: t.text),
                      ),
                      const SizedBox(height: 8),
                      GrassBagSegmentedControl(
                        labels: const ['自动托管', 'Desktop 核心', '命令行核心', '外部实例'],
                        selectedIndex: switch (macConfiguredMode) {
                          'desktop' => 1,
                          'cli' => 2,
                          'external' => 3,
                          _ => 0,
                        },
                        tier: tier,
                        onSelected: (idx) {
                          final nextMode = switch (idx) {
                            1 => 'desktop',
                            2 => 'cli',
                            3 => 'external',
                            _ => 'auto',
                          };
                          unawaited(ctrl.setMacDshEngineMode(nextMode));
                        },
                      ),
                    ],
                  ),
                ),
                GrassBagListTile(
                  leading: GrassBagSquircleIcon(
                    icon: CupertinoIcons.desktopcomputer,
                    color: macDesktopInfo['healthy'] == true ? t.ok : t.text3,
                    size: 34,
                    iconSize: 16,
                  ),
                  title: Text('${kernel.desktopCoreLabel} 核心', style: TextStyle(fontWeight: FontWeight.w600, color: t.text)),
                  subtitle: Text(
                    macDesktopInfo['healthy'] == true
                        ? 'v${macDesktopInfo['version'] ?? '已安装'} · ${macDesktopInfo['profileReady'] == true ? '复用 ${kernel.desktopProfilePathHint} 全量配置与插件' : '首次运行自动初始化配置'}'
                        : (macDesktopInfo['installed'] == true
                            ? (macDesktopInfo['error']?.toString() ?? '应用包不完整')
                            : '未检测到 ${kernel.desktopBundleName}'),
                  ),
                  trailing: Text(
                    macManagedRunning && macActiveCore == 'desktop'
                        ? '运行中'
                        : (macDesktopInfo['healthy'] == true ? '就绪' : '未安装'),
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: macManagedRunning && macActiveCore == 'desktop'
                          ? t.ok
                          : (macDesktopInfo['healthy'] == true ? t.primary : t.text3),
                    ),
                  ),
                ),
                GrassBagListTile(
                  leading: GrassBagSquircleIcon(
                    icon: CupertinoIcons.chevron_left_slash_chevron_right,
                    color: macCliInfo['healthy'] == true
                        ? t.ok
                        : (macCliInfo['installed'] == true ? t.warn : t.text3),
                    size: 34,
                    iconSize: 16,
                  ),
                  title: Text('$kernelShortName 命令行核心（CLI）', style: TextStyle(fontWeight: FontWeight.w600, color: t.text)),
                  subtitle: Text(
                    macCliInfo['healthy'] == true
                        ? 'v${macCliInfo['version'] ?? '已安装'} · ${macCliInfo['binPath'] ?? kernel.cliBinaryName}'
                        : (macCliInfo['installed'] == true
                            ? (macCliInfo['error']?.toString().isNotEmpty == true
                                ? macCliInfo['error'].toString()
                                : '已安装但状态异常')
                            : (macCanInstallCli
                                ? '未安装 ${kernel.corePackageName}，点击右侧可一键安装'
                                : '未检测到 ${kernel.cliBinaryName} 命令（需 Node.js / npm）')),
                  ),
                  trailing: (macCliInfo['healthy'] != true && macCanInstallCli)
                      ? GrassBagSecondaryGlassButton(
                          label: macInstallingCli
                              ? '安装中…'
                              : (macCliInfo['installed'] == true ? '修复安装' : '一键安装'),
                          height: 30,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          tier: tier,
                          insideGlass: true,
                          enabled: !macInstallingCli,
                          accentForeground: true,
                          onTap: macInstallingCli ? null : () => unawaited(ctrl.installMacDshCliCore()),
                        )
                      : Text(
                          macManagedRunning && macActiveCore == 'cli'
                              ? '运行中'
                              : (macCliInfo['healthy'] == true ? '就绪' : '未安装'),
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: macManagedRunning && macActiveCore == 'cli'
                                ? t.ok
                                : (macCliInfo['healthy'] == true ? t.primary : t.text3),
                          ),
                        ),
                ),
                GrassBagListTile(
                  leading: GrassBagSquircleIcon(
                    icon: CupertinoIcons.doc_text,
                    color: t.primary,
                    size: 34,
                    iconSize: 16,
                  ),
                  title: const Text('查看本机核心运行日志'),
                  subtitle: Text(
                    appState.engineLogs.isEmpty
                        ? '查看 GrassBag 托管启动过程与诊断信息'
                        : '已记录 ${appState.engineLogs.length} 行运行日志',
                  ),
                  showChevron: true,
                  onTap: () => unawaited(_showMacEngineLogsSheet(tier)),
                ),
              ],
            ),
          ],
          if (isAndroidLocal) ...[
            const SizedBox(height: 16),
            GrassBagGroupedSection(
              header: '容器维护',
              dividerIndent: 62,
              children: [
                if (isIosLocal)
                  GrassBagListTile(
                    leading: GrassBagSquircleIcon(
                      icon: CupertinoIcons.bolt_fill,
                      color: t.primary,
                      size: 34,
                      iconSize: 16,
                    ),
                    title: const Text('运行架构'),
                    subtitle: Text(
                      isIosLightweight
                          ? 'NodeMobile 轻量运行 $kernelShortName'
                          : 'NodeMobile 运行 $kernelShortName，iSH 运行终端',
                    ),
                    trailing: Text(
                      isIosLightweight ? 'NodeMobile 24' : 'iSH + NodeMobile',
                      style: TextStyle(fontSize: 12, color: t.text3),
                    ),
                  )
                else
                GrassBagListTile(
                  leading: GrassBagSquircleIcon(
                    icon: CupertinoIcons.bolt_fill,
                    color: t.primary,
                    size: 34,
                    iconSize: 16,
                  ),
                  title: const Text('容器启动器模式'),
                  subtitle: const Text('启动失败时可试用 PRoot 兼容模式'),
                  trailing: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 148),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(
                          child: Text(
                            () {
                              final configuredProot =
                                  rt.configuredExecutorMode.startsWith('proot');
                              final fellBackToProot = !configuredProot &&
                                  rt.engineRunning &&
                                  rt.executorMode.startsWith('proot');
                              if (configuredProot) return '兼容 (PRoot)';
                              if (fellBackToProot) return '高速 (回退 PRoot)';
                              return '高速 (tawcroot)';
                            }(),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12.5, color: t.text3),
                          ),
                        ),
                        const SizedBox(width: 4),
                        Icon(CupertinoIcons.chevron_right, size: 13.5, color: t.text3),
                      ],
                    ),
                  ),
                  onTap: () {
                    final isProot = rt.configuredExecutorMode.startsWith('proot');
                    showGrassBagSheet<void>(
                      context,
                      title: '容器启动器模式',
                      subtitle: '切换后需重启引擎',
                      bodyBuilder: (sheetCtx) {
                        final st = GrassBagTokens.of(sheetCtx);
                        return GrassBagSheetSection(
                          dividerIndent: 52,
                          children: [
                            GrassBagListTile(
                              leading: GrassBagSquircleIcon(
                                icon: CupertinoIcons.bolt_fill,
                                color: st.primary,
                                size: 32,
                                iconSize: 15,
                                filled: !isProot,
                              ),
                              title: const Text('高速模式（推荐）'),
                              subtitle: const Text('启动更快，多数机型适用'),
                              trailing: !isProot
                                  ? Icon(CupertinoIcons.checkmark_circle_fill, size: 18, color: st.primary)
                                  : null,
                              onTap: () {
                                ctrl.setLauncherMode('高速模式');
                                Navigator.of(sheetCtx).pop();
                              },
                            ),
                            GrassBagListTile(
                              leading: GrassBagSquircleIcon(
                                icon: CupertinoIcons.shield_lefthalf_fill,
                                color: st.warn,
                                size: 32,
                                iconSize: 15,
                                filled: isProot,
                              ),
                              title: const Text('兼容模式（PRoot）'),
                              subtitle: const Text('高速模式无法启动时使用'),
                              trailing: isProot
                                  ? Icon(CupertinoIcons.checkmark_circle_fill, size: 18, color: st.primary)
                                  : null,
                              onTap: () {
                                ctrl.setLauncherMode('兼容模式');
                                Navigator.of(sheetCtx).pop();
                              },
                            ),
                          ],
                        );
                      },
                    );
                  },
                ),
                GrassBagListTile(
                  leading: GrassBagSquircleIcon(
                    icon: CupertinoIcons.cloud_download_fill,
                    color: t.primary,
                    size: 34,
                    iconSize: 16,
                  ),
                  title: const Text('运行环境下载源'),
                  subtitle: Text(
                    rt.hasBundledRuntimePayloads
                        ? '当前安装包已内置 ${rt.bootstrapCoreLabel} 离线环境'
                        : [if (rt.runtimeReleaseTag.isNotEmpty) rt.runtimeReleaseTag, '支持断点续传'].join(' · '),
                  ),
                  trailing: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 148),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(
                          child: Text(
                            rt.runtimeMirrorDisplayLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12.5, color: t.text3),
                          ),
                        ),
                        const SizedBox(width: 4),
                        Icon(CupertinoIcons.chevron_right, size: 13.5, color: t.text3),
                      ],
                    ),
                  ),
                  onTap: () => showRuntimeMirrorSheet(context, ref),
                ),
                if (isIosLocal)
                  GrassBagListTile(
                    leading: GrassBagSquircleIcon(
                      icon: CupertinoIcons.folder_fill,
                      color: t.ok,
                      size: 34,
                      iconSize: 16,
                    ),
                    title: const Text('「文件」共享目录'),
                    subtitle: const Text('在系统「文件 → GrassBag」访问工作区'),
                    trailing: Text('已开启', style: TextStyle(fontSize: 12, color: t.ok)),
                  )
                else
                Builder(
                  builder: (_) {
                    final needsStoragePerm = GrassBagNativeBridge.instance.isAndroidNative &&
                        !appState.nativePermissions.allFilesGranted;
                    return GrassBagListTile(
                      leading: GrassBagSquircleIcon(
                        icon: CupertinoIcons.folder_fill,
                        color: (host.sdcardMounted && needsStoragePerm) ? t.warn : t.ok,
                        size: 34,
                        iconSize: 16,
                      ),
                      title: const Text('访问手机存储 (/sdcard)'),
                      subtitle: Text(
                        (host.sdcardMounted && needsStoragePerm)
                            ? '需授予「所有文件访问权限」，点击前往'
                            : '读写下载与文档目录',
                        style: (host.sdcardMounted && needsStoragePerm)
                            ? TextStyle(color: t.warn)
                            : null,
                      ),
                      trailing: GrassBagGlassSwitch(
                        value: host.sdcardMounted,
                        tier: tier,
                        onChanged: (next) async {
                          ctrl.toggleSdcardMounted();
                          if (next && needsStoragePerm && context.mounted) {
                            final go = await showGrassBagConfirmDialog(
                              context,
                              title: '需要存储权限',
                              message: '需授予「所有文件访问权限」才能读写下载与文档目录。',
                              confirmLabel: '前往设置',
                            );
                            if (go) {
                              unawaited(GrassBagNativeBridge.instance.openPermissionSettings('storage'));
                            }
                          }
                        },
                      ),
                      onTap: (host.sdcardMounted && needsStoragePerm)
                          ? () => unawaited(
                                GrassBagNativeBridge.instance.openPermissionSettings('storage'),
                              )
                          : null,
                    );
                  },
                ),
                GrassBagListTile(
                  leading: GrassBagSquircleIcon(
                    icon: CupertinoIcons.globe,
                    color: t.primaryHi,
                    size: 34,
                    iconSize: 16,
                  ),
                  title: const Text('继承系统代理'),
                  subtitle: const Text('自动同步当前 Wi-Fi 代理'),
                  trailing: GrassBagGlassSwitch(
                    value: appState.useSystemProxy,
                    tier: tier,
                    onChanged: (v) => ctrl.setEngineFlags(proxy: v),
                  ),
                ),
                GrassBagListTile(
                  leading: GrassBagSquircleIcon(
                    icon: rt.initialized
                        ? CupertinoIcons.checkmark_shield_fill
                        : CupertinoIcons.arrow_down_circle_fill,
                    color: rt.initialized ? t.ok : t.primary,
                    size: 34,
                    iconSize: 16,
                  ),
                  title: Text(
                    rt.initialized
                        ? '校验 / 修复本机容器'
                        : (!rt.hasBundledRuntimePayloads
                            ? (rt.cachedRuntimePendingVerification
                                ? '校验并部署本机容器'
                                : rt.hasPartialDownload ? '继续下载并部署本机容器' : '下载并部署本机容器')
                            : '一键初始化本机容器'),
                  ),
                  subtitle: Text(
                    containerMaintenanceBlocked
                        ? '正在更新 $kernelShortName，更新结束后可校验或修复'
                        : '系统分区 ${rt.activeSlot} · ${rt.initialized ? (isIosLightweight ? '本机引擎已就绪，点击可原地校验完整性' : '容器已就绪，点击可原地校验完整性') : (!rt.hasBundledRuntimePayloads ? '${isIosLightweight ? 'NodeMobile 24（轻量模式）' : (isIosLocal ? 'Alpine 3.21 + NodeMobile 24' : 'Ubuntu 24.04.5 + Node 24')} + $kernelShortName（${rt.runtimeDownloadSummary}）' : '离线解压 ${isIosLightweight ? 'NodeMobile 24（轻量模式）' : (isIosLocal ? 'Alpine 3.21 + NodeMobile 24' : 'Ubuntu 24.04.5 + Node 24')} + $kernelShortName')}',
                  ),
                  trailing: _SmallPill(
                    label: rt.initialized
                        ? '已就绪'
                        : (!rt.hasBundledRuntimePayloads
                            ? rt.runtimeDownloadBadge
                            : '待部署'),
                    bg: rt.initialized ? t.okSoft : t.primarySoft,
                    fg: rt.initialized ? t.ok : t.primary,
                  ),
                  onTap: containerMaintenanceBlocked
                      ? null
                      : () => unawaited(triggerLocalRuntimeBootstrapWithGuard(context, ref)),
                ),
                GrassBagListTile(
                  leading: GrassBagSquircleIcon(
                    icon: CupertinoIcons.trash_fill,
                    color: t.warn,
                    size: 34,
                    iconSize: 15,
                  ),
                  title: const Text('清理容器缓存'),
                  subtitle: const Text('清理临时文件与缓存，保留 /root'),
                  showChevron: true,
                  onTap: ctrl.cleanLocalCache,
                ),
                GrassBagListTile(
                  leading: GrassBagSquircleIcon(
                    icon: CupertinoIcons.arrow_2_circlepath,
                    color: t.dusk,
                    size: 34,
                    iconSize: 16,
                  ),
                  title: Text(isIosLightweight ? '保留 /root 重建本机引擎' : '保留 /root 重建容器'),
                  subtitle: Text(containerMaintenanceBlocked
                      ? '$kernelShortName 更新中，稍后可重建'
                      : (isIosLightweight
                          ? '重装本机引擎，保留 /root 资料'
                          : '重装 ${isIosLocal ? 'Alpine' : 'Ubuntu'}，保留 /root 资料')),
                  showChevron: !containerMaintenanceBlocked,
                  onTap: containerMaintenanceBlocked ? null : () async {
                    if (_confirmingRebuild) return;
                    _confirmingRebuild = true;
                    try {
                      await triggerLocalRuntimeBootstrapWithGuard(context, ref, rebuild: true);
                    } finally {
                      _confirmingRebuild = false;
                    }
                  },
                ),
                GrassBagListTile(
                  leading: GrassBagSquircleIcon(
                    icon: CupertinoIcons.lock_shield_fill,
                    color: t.primary,
                    size: 34,
                    iconSize: 16,
                  ),
                  title: const Text('加密备份与恢复'),
                  subtitle: Text('备份运行时与 ${kernel.configDirName} 配置，支持校验恢复'),
                  showChevron: true,
                  onTap: () {
                    showGrassBagSheet<void>(
                      context,
                      title: '加密备份与恢复',
                      subtitle: '包含运行时与 ${kernel.containerConfigDirPath}（单文件 ≤8 MB，总计 ≤64 MB）',
                      bodyBuilder: (_) => const _BackupPassphraseSheetBody(),
                    );
                  },
                ),
              ],
            ),
            const _EngineLogsConsole(
              showSummaryWhenEmpty: false,
              maxLines: 10,
              topSpacing: 16,
              headerPrefix: '本机容器启动日志',
              forceLocal: true,
            ),
            const SizedBox(height: 16),
            GrassBagGroupedSection(
              header: '容器工具链',
              dividerIndent: 56,
              children: [
                if (isIosLightweight)
                  GrassBagListTile(
                    key: const ValueKey('settings-lightweight-toolchain-notice'),
                    leading: GrassBagSquircleIcon(
                      icon: CupertinoIcons.desktopcomputer,
                      color: t.primary,
                      size: 32,
                      iconSize: 15,
                    ),
                    title: Text(
                      '轻量模式说明',
                      style: TextStyle(fontWeight: FontWeight.w600, color: t.text),
                    ),
                    subtitle: const Text(
                      '当前为轻量模式（未启用 iSH），如需完整 Linux 终端与命令行工具请连接配对 Mac/Linux 主机',
                    ),
                    trailing: GrassBagSecondaryGlassButton(
                      key: const ValueKey('settings-lightweight-connect-host-btn'),
                      label: '连接主机',
                      height: 32,
                      padding: const EdgeInsets.symmetric(horizontal: 11),
                      tier: tier,
                      insideGlass: true,
                      onTap: () => showHostQuickSheet(context, ref),
                    ),
                  )
                else
                for (final tk in appState.containerToolkits)
                  GrassBagListTile(
                    leading: tk.installing
                        ? GrassBagFresnelGlassSurface(
                            borderRadius: 9,
                            innerWell: true,
                            tintColor: t.primary.withValues(alpha: t.isDark ? 0.22 : 0.14),
                            width: 32,
                            height: 32,
                            alignment: Alignment.center,
                            child: GrassBagActivityIndicator(radius: 7.5, color: t.primary),
                          )
                        : GrassBagSquircleIcon(
                            icon: rt.installedToolkits.contains(tk.id) ? CupertinoIcons.checkmark_alt_circle_fill : CupertinoIcons.cube_box,
                            color: rt.installedToolkits.contains(tk.id) ? t.ok : t.primary,
                            size: 32,
                            iconSize: 15,
                          ),
                    title: Text(tk.name, style: TextStyle(fontWeight: FontWeight.w600, color: t.text)),
                    subtitle: Text(
                      tk.installing ? '正在部署中（可在上方容器日志查看实时进度）…' : '${tk.desc} · ${tk.sizeLabel}',
                    ),
                    trailing: rt.installedToolkits.contains(tk.id)
                        ? Text('已安装', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.ok))
                        : !tk.installing && !rt.toolkitInventoryComplete
                            ? Text(
                                rt.containerExtracted ? '尚未核对' : '需要容器',
                                style: TextStyle(fontSize: 12, color: t.text3),
                              )
                            : GrassBagSecondaryGlassButton(
                            label: tk.installing ? '部署中…' : '安装',
                            height: 32,
                            padding: const EdgeInsets.symmetric(horizontal: 11),
                            tier: tier,
                            insideGlass: true,
                            enabled: !tk.installing,
                            onTap: tk.installing ? null : () => ctrl.installContainerToolkit(tk.id),
                          ),
                  ),
              ],
            ),
          ],
        ],
      );
    }

    // Remote Host Detail: Zero-Plugin Direct Mode + In-App WebView Login + 30-Day Cookie + Optional Helper!
    final errCode = host.displayErrorCode;
    final isAuthError = errCode == 'needs_auth' || errCode == 'html_proxy';
    final isUntrustedHost = errCode == 'untrusted_host';
    final isTlsError = errCode == 'tls_cert';
    final isBridgedReady = host.bridged && host.online;
    final isDirectReady = host.directMode && host.online;
    final canWebViewLogin = !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.android ||
            defaultTargetPlatform == TargetPlatform.iOS ||
            defaultTargetPlatform == TargetPlatform.macOS);
    final parsedUri = Uri.tryParse(host.address);
    final hostLiteral = parsedUri?.host ?? host.address;
    final portFlag = (parsedUri != null &&
            parsedUri.hasPort &&
            parsedUri.port != kernel.descriptor.defaultPort)
        ? ' --port ${parsedUri.port}'
        : '';
    final isIpv6Host = hostLiteral.contains(':') && !hostLiteral.startsWith('[');
    final formattedHost = isIpv6Host ? '[$hostLiteral]' : hostLiteral;
    final isIpHost = RegExp(r'^(\d{1,3}\.){3}\d{1,3}$').hasMatch(hostLiteral) || isIpv6Host;
    final suggestedStartCmd = isUntrustedHost
        ? (isIpHost
            ? '${kernel.cliWebCommand} --host $hostLiteral$portFlag --no-open'
            : '${kernel.cliWebCommand} --trusted-host ${parsedUri?.hasPort == true ? '$formattedHost:${parsedUri!.port}' : formattedHost}$portFlag --no-open')
        : '${kernel.cliWebCommand} --host ${isIpHost ? hostLiteral : '<局域网IP>'}$portFlag --no-open';

    void openTokenEditorSheet() {
      showGrassBagSheet<void>(
        context,
        title: '配置访问令牌 / 粘贴启动链接',
        subtitle: '支持粘贴完整 ${kernel.cliWebCommand}: http://.../?token=... 或纯 Token（留空可清空）',
        bodyBuilder: (_) => _HostTokenSheetBody(host: host),
      );
    }

    Future<void> openWebLoginPage() async {
      final cookie = await Navigator.of(context).push<String>(
        GrassBagAdaptivePageRoute<String>(
          builder: (_) => RemoteWebLoginPage(
            hostName: host.name,
            baseAddress: host.address,
            allowBadCertificates: host.allowBadCertificates,
          ),
        ),
      );
      if (cookie != null && cookie.trim().isNotEmpty) {
        await ctrl.updateHostCookie(host.id, cookie, switchAndConnect: true);
      }
    }

    void openOptionalHelperSheet() {
      showGrassBagSheet<void>(
        context,
        title: kernel.formatOptionalHelperTitle(),
        subtitle: '当前免插件直连已可完整使用；安装助手可额外启用断线增量续传与 SDUI 扩展',
        bodyBuilder: (_) => _InstallHelperSheetBody(host: host),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GrassBagCard(
          borderRadius: 24,
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  GrassBagSquircleIcon(
                    icon: isAuthError
                        ? CupertinoIcons.lock_shield_fill
                        : CupertinoIcons.desktopcomputer,
                    color: host.isConnectedUsable
                        ? t.ok
                        : (isAuthError ? t.primary : (isTlsError ? t.warn : t.err)),
                    size: 38,
                    iconSize: 19,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(host.name, style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w600, color: t.text)),
                        Tooltip(
                          message: '点击复制主机地址',
                          child: GrassBagSpringTap(
                            enablePointerGlow: false,
                            haptic: true,
                            onTap: () {
                              Clipboard.setData(ClipboardData(text: host.address));
                              ctrl.showToast('已复制主机地址', tone: ToastTone.ok);
                            },
                            child: Text(
                              host.address,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontFamily: 'monospace', fontSize: 11.5, color: t.text3),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  _SmallPill(
                    label: host.isConnectedUsable
                        ? '${host.bridged ? '增强' : '直连'} · ${host.latency}'
                        : (isAuthError
                            ? '待授权'
                            : (isUntrustedHost ? '地址未在白名单' : (isTlsError ? '证书异常' : '未连接'))),
                    bg: host.isConnectedUsable
                        ? t.okSoft
                        : (isAuthError ? t.primarySoft : (isTlsError ? t.warnSoft : t.errSoft)),
                    fg: host.isConnectedUsable
                        ? t.ok
                        : (isAuthError ? t.primary : (isTlsError ? t.warn : t.err)),
                  ),
                ],
              ),
              if (host.lastError != null && host.lastError!.isNotEmpty) ...[
                const SizedBox(height: 10),
                GrassBagFresnelGlassSurface(
                  borderRadius: 14,
                  innerWell: true,
                  tintColor: isAuthError ? t.primarySoft : (isTlsError ? t.warnSoft : t.errSoft),
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SelectableText(
                        host.lastError!,
                        contextMenuBuilder: buildGrassBagEditableContextMenu,
                        style: TextStyle(
                          fontSize: 12,
                          height: 1.45,
                          color: isAuthError ? t.primary : (isTlsError ? t.warn : t.err),
                        ),
                      ),
                      if (isUntrustedHost || errCode == 'unreachable') ...[
                        const SizedBox(height: 8),
                        Tooltip(
                          message: '点击复制远程启动命令',
                          child: GrassBagSpringTap(
                            enablePointerGlow: false,
                            haptic: true,
                            onTap: () {
                              Clipboard.setData(ClipboardData(text: suggestedStartCmd));
                              ctrl.showToast('已复制远程启动命令', tone: ToastTone.ok);
                            },
                            child: GrassBagFresnelGlassSurface(
                              borderRadius: 10,
                              innerWell: true,
                              interactive: true,
                              tintColor: t.bgSolid.withValues(alpha: t.isDark ? 0.58 : 0.84),
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      suggestedStartCmd,
                                      style: TextStyle(
                                        fontFamily: 'monospace',
                                        fontSize: 11.5,
                                        color: t.text,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Icon(CupertinoIcons.doc_on_doc, size: 14, color: t.primary),
                                ],
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 6),
                        GrassBagSecondaryGlassButton(
                          label: '复制桌面端一键指令（免命令）',
                          icon: CupertinoIcons.sparkles,
                          height: 32,
                          tier: tier,
                          insideGlass: true,
                          accentForeground: true,
                          onTap: () {
                            Clipboard.setData(
                              const ClipboardData(text: RemoteHostConnectCard.desktopGuiPrompt),
                            );
                            ctrl.showToast(
                              '已复制一键指令，粘贴发给电脑端 ${kernel.desktopAppDisplayName} 即可开启共享',
                              tone: ToastTone.ok,
                            );
                          },
                        ),
                      ],
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 14),
              if (isAuthError) ...[
                Row(
                  children: [
                    if (host.isHtmlProxyAuth && canWebViewLogin && !host.isDesktopLanBridge) ...[
                      Expanded(
                        child: GrassBagPrimaryGlassButton(
                          label: 'App 内网页登录',
                          icon: CupertinoIcons.globe,
                          tier: tier,
                          insideGlass: true,
                          onTap: openWebLoginPage,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: GrassBagSecondaryGlassButton(
                          label: '粘贴链接 / Token',
                          icon: CupertinoIcons.lock_open_fill,
                          tier: tier,
                          insideGlass: true,
                          onTap: () => showRemoteHostAuthSheet(context, ref, host),
                        ),
                      ),
                    ] else ...[
                      Expanded(
                        child: GrassBagPrimaryGlassButton(
                          label: '粘贴链接 / Token 并授权',
                          icon: CupertinoIcons.lock_open_fill,
                          tier: tier,
                          insideGlass: true,
                          onTap: () => showRemoteHostAuthSheet(context, ref, host),
                        ),
                      ),
                      if (canWebViewLogin && !host.isDesktopLanBridge) ...[
                        const SizedBox(width: 8),
                        Expanded(
                          child: GrassBagSecondaryGlassButton(
                            label: '网页登录',
                            icon: CupertinoIcons.globe,
                            tier: tier,
                            insideGlass: true,
                            onTap: openWebLoginPage,
                          ),
                        ),
                      ],
                    ],
                  ],
                ),
                const SizedBox(height: 8),
              ] else if (isTlsError && !host.allowBadCertificates) ...[
                GrassBagPrimaryGlassButton(
                  label: '信任自签名证书并重连',
                  icon: CupertinoIcons.checkmark_shield_fill,
                  tier: tier,
                  insideGlass: true,
                  onTap: () => ctrl.setHostAllowBadCertificates(host.id, true),
                ),
                const SizedBox(height: 8),
              ],
              if (!isCurrent)
                GrassBagPrimaryGlassButton(
                  label: '切换到此主机',
                  tier: tier,
                  insideGlass: true,
                  onTap: () => ctrl.switchHost(host.id),
                )
              else
                Row(
                  children: [
                    Expanded(
                      child: GrassBagFresnelGlassSurface(
                        borderRadius: 12,
                        innerWell: true,
                        tintColor: t.primarySoft,
                        height: 36,
                        alignment: Alignment.center,
                        child: Text(
                          '当前正在使用此主机',
                          style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: t.primary),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    GrassBagSecondaryGlassButton(
                      label: '重新检测',
                      height: 36,
                      padding: const EdgeInsets.symmetric(horizontal: 11),
                      tier: tier,
                      insideGlass: true,
                      onTap: () => ctrl.probeAndRefreshHost(host.id),
                    ),
                    if (!host.isLocal) ...[
                      const SizedBox(width: 8),
                      GrassBagSecondaryGlassButton(
                        label: '切回本机',
                        height: 36,
                        padding: const EdgeInsets.symmetric(horizontal: 11),
                        tier: tier,
                        insideGlass: true,
                        accentForeground: true,
                        onTap: () => ctrl.switchHost('local'),
                      ),
                    ],
                  ],
                ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        Padding(
          padding: const EdgeInsets.only(left: 6, bottom: 6),
          child: Text('连接模式与能力', style: TextStyle(fontSize: 12, color: t.text3)),
        ),
        GrassBagCard(
          borderRadius: 24,
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  GrassBagSquircleIcon(
                    icon: isBridgedReady
                        ? CupertinoIcons.bolt_circle_fill
                        : (isDirectReady
                            ? CupertinoIcons.checkmark_seal_fill
                            : CupertinoIcons.lock_shield_fill),
                    color: isBridgedReady ? t.primary : (isDirectReady ? t.ok : t.warn),
                    size: 36,
                    iconSize: 17,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          isBridgedReady
                              ? '增强模式 · 已装连接助手'
                              : (isDirectReady
                                  ? '原生直连 · 免插件可用'
                                  : (isAuthError ? '等待一次鉴权' : '免插件直连通道')),
                          style: TextStyle(fontWeight: FontWeight.w600, color: t.text),
                        ),
                        Text(
                          isBridgedReady
                              ? (host.helperVersion?.isNotEmpty == true
                                  ? '助手 v${host.helperVersion} · $kernelShortName ${host.dshVersion}'
                                  : '已连接助手 · $kernelShortName ${host.dshVersion}')
                              : (isDirectReady
                                  ? '直连原版 $kernelShortName ${host.dshVersion} · 无需在远程安装插件'
                                  : '兼容原版 ${kernel.cliWebCommand}（无需安装任何插件）'),
                          style: TextStyle(fontSize: 12, color: t.text3),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Text(
                isBridgedReady
                    ? '已安装连接助手，支持断线续传、终端、文件对比与扩展面板。'
                    : (isDirectReady
                        ? '已通过原生协议直连，支持对话、模型配置、文件与终端。'
                        : '免插件直连原版 ${kernel.cliWebCommand}；需要断线续传或扩展面板时可安装助手。'),
                style: TextStyle(fontSize: 12.5, height: 1.5, color: t.text2),
              ),
              const SizedBox(height: 14),
              if (isBridgedReady)
                host.helperUpdateAvailable
                    ? Row(
                        children: [
                          Expanded(
                            child: GrassBagSecondaryGlassButton(
                              label: '检查连通性',
                              tier: tier,
                              insideGlass: true,
                              onTap: () => ctrl.probeAndRefreshHost(host.id),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: GrassBagPrimaryGlassButton(
                              label: host.installing
                                  ? '升级中…'
                                  : '升级助手 (v${host.helperLatestVersion ?? kBundledGbridgeVersion})',
                              tier: tier,
                              insideGlass: true,
                              enabled: !host.installing,
                              onTap: host.installing
                                  ? null
                                  : () => ctrl.installHelperOnHost(host.id, forceUpgrade: true),
                            ),
                          ),
                        ],
                      )
                    : GrassBagSecondaryGlassButton(
                        label: '检查连通性与助手状态',
                        tier: tier,
                        insideGlass: true,
                        onTap: () => ctrl.probeAndRefreshHost(host.id),
                      )
              else if (isDirectReady)
                Row(
                  children: [
                    Expanded(
                      child: GrassBagSecondaryGlassButton(
                        label: '检查连通性',
                        tier: tier,
                        insideGlass: true,
                        onTap: () => ctrl.probeAndRefreshHost(host.id),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: GrassBagSecondaryGlassButton(
                        label: host.installing ? '安装中…' : '可选：安装助手',
                        tier: tier,
                        insideGlass: true,
                        enabled: !host.installing,
                        onTap: host.installing ? null : openOptionalHelperSheet,
                      ),
                    ),
                  ],
                )
              else
                GrassBagSecondaryGlassButton(
                  label: '立即探测并连接',
                  tier: tier,
                  insideGlass: true,
                  onTap: () => ctrl.probeAndRefreshHost(host.id),
                ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        GrassBagGroupedSection(
          children: [
            if (canWebViewLogin && !host.isDesktopLanBridge)
              GrassBagListTile(
                title: const Text('App 内网页登录'),
                subtitle: Text(
                  host.hasSavedCookie
                      ? '已缓存 30 天凭证，点击可重新登录'
                      : '适用于反向代理、SSO 或一次性链接',
                ),
                showChevron: true,
                onTap: openWebLoginPage,
              ),
            GrassBagListTile(
              title: const Text('名称与地址'),
              subtitle: Text('${host.name} · ${host.address}'),
              showChevron: true,
              onTap: () {
                showGrassBagSheet<void>(
                  context,
                  title: '编辑远程主机',
                  bodyBuilder: (_) => _HostEditSheetBody(host: host),
                );
              },
            ),
            GrassBagListTile(
              title: const Text('访问令牌 Token'),
              subtitle: Text(
                (host.token != null && host.token!.isNotEmpty)
                    ? '已配置'
                    : (host.hasSavedCookie ? '使用网页登录凭证' : '未配置'),
              ),
              showChevron: true,
              onTap: openTokenEditorSheet,
            ),
            if (host.hasSavedCookie)
              GrassBagListTile(
                title: const Text('清除登录凭证'),
                subtitle: const Text('下次连接需重新授权'),
                onTap: () async {
                  final ok = await showGrassBagConfirmDialog(
                    context,
                    title: '清除「${host.name}」的登录凭证？',
                    message: '清除后下次连接需重新授权。',
                    confirmLabel: '清除',
                    isDestructive: true,
                  );
                  if (ok) ctrl.clearHostCookie(host.id);
                },
              ),
            GrassBagListTile(
              title: const Text('信任自签名 HTTPS 证书'),
              subtitle: const Text('用于局域网 / Tailscale / Caddy'),
              trailing: GrassBagGlassSwitch(
                value: host.allowBadCertificates,
                tier: tier,
                onChanged: (v) => ctrl.setHostAllowBadCertificates(host.id, v),
              ),
            ),
            if (!host.isDesktopLanBridge ||
                (isCurrent &&
                    ref.watch(appProvider.select(
                          (s) => s.liveCapabilities?.domains['webTicket']?.ok == true,
                        ))))
              GrassBagListTile(
                title: const Text('在官方网页版中打开'),
                showChevron: true,
                onTap: () async {
                  if (isCurrent) {
                    onOpenWebUi();
                    return;
                  }
                  if (_openingWebUi) return;
                  setState(() => _openingWebUi = true);
                  try {
                    final ticketUrl = await ctrl.createWebUiTicketUrl(host: host);
                    if (!context.mounted) return;
                    if (ticketUrl == null && host.isDesktopLanBridge) {
                      ctrl.showToast(
                        kernel.formatUpgradeBridgePluginToast(),
                        tone: ToastTone.warn,
                      );
                      return;
                    }
                    Navigator.of(context).push(
                      GrassBagAdaptivePageRoute<void>(
                        builder: (_) => OfficialWebPage(
                          initialUrl: ticketUrl ?? host.address,
                          hostName: host.name,
                          allowBadCertificates: host.allowBadCertificates,
                        ),
                      ),
                    );
                  } finally {
                    if (mounted) setState(() => _openingWebUi = false);
                  }
                },
              ),
          ],
        ),
        const SizedBox(height: 14),
        GrassBagGroupedSection(
          children: [
            GrassBagListTile(
              title: Text(
                '移除此远程主机',
                style: TextStyle(color: t.err, fontWeight: FontWeight.w500),
              ),
              onTap: () async {
                final ok = await showGrassBagConfirmDialog(
                  context,
                  title: '移除「${host.name}」？',
                  message: '移除后仅断开本机记录，不会影响远程电脑上的数据与服务。',
                  confirmLabel: '移除',
                  isDestructive: true,
                );
                if (ok) onRemove();
              },
            ),
          ],
        ),
      ],
    );
  }
}

class _BackupPassphraseSheetBody extends ConsumerStatefulWidget {
  const _BackupPassphraseSheetBody();

  @override
  ConsumerState<_BackupPassphraseSheetBody> createState() => _BackupPassphraseSheetBodyState();
}

class _BackupPassphraseSheetBodyState extends ConsumerState<_BackupPassphraseSheetBody> {
  final _passCtrl = TextEditingController();
  final _confirmCtrl = TextEditingController();
  final _restorePassCtrl = TextEditingController();
  final _confirmFocus = FocusNode();
  int _tab = 0; // 0 = 加密导出, 1 = 校验并恢复
  bool _obscure = true;
  bool _busy = false;
  String? _err;
  Map<String, dynamic>? _exportResult;
  List<Map<String, dynamic>> _backups = const [];
  String? _selectedBackupPath;
  Map<String, dynamic>? _previewResult;

  @override
  void initState() {
    super.initState();
    unawaited(_loadBackups());
  }

  @override
  void dispose() {
    _passCtrl.dispose();
    _confirmCtrl.dispose();
    _restorePassCtrl.dispose();
    _confirmFocus.dispose();
    super.dispose();
  }

  Future<void> _loadBackups() async {
    final res = await ref.read(appProvider.notifier).listEncryptedBackups();
    if (!mounted) return;
    final raw = res['backups'];
    final list = raw is List
        ? raw.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList(growable: false)
        : const <Map<String, dynamic>>[];
    setState(() {
      _backups = list;
      if (_selectedBackupPath == null && list.isNotEmpty) {
        _selectedBackupPath = list.first['path']?.toString();
      }
    });
  }

  Future<void> _submitExport() async {
    if (_busy) return;
    final p = _passCtrl.text.trim();
    final c = _confirmCtrl.text.trim();
    if (p.length < 6) {
      setState(() => _err = '请输入至少 6 位加密口令，避免使用弱口令');
      return;
    }
    if (p != c) {
      setState(() => _err = '两次输入的加密口令不一致，请核对后再导出');
      return;
    }
    setState(() {
      _busy = true;
      _err = null;
    });
    final res = await ref.read(appProvider.notifier).exportEncryptedBackup(p);
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (res['ok'] == true) {
        _exportResult = res;
      } else {
        _err = res['error']?.toString() ?? '导出失败';
      }
    });
    unawaited(_loadBackups());
  }

  Future<void> _shareExportedFile() async {
    final path = _exportResult?['path']?.toString();
    final filename = _exportResult?['filename']?.toString() ?? 'GrassBag-Backup.gbag.enc';
    if (path == null || path.isEmpty) return;
    final ok = await GrassBagNativeBridge.instance.shareBackupFile(path, filename);
    if (!ok && mounted) {
      ref.read(appProvider.notifier).showToast('调用系统分享失败，文件仍保留在应用下载目录', tone: ToastTone.warn);
    }
  }

  Future<void> _previewSelectedBackup() async {
    if (_busy) return;
    final path = _selectedBackupPath;
    final pass = _restorePassCtrl.text.trim();
    if (path == null || path.isEmpty) {
      setState(() => _err = '请先选择一个加密备份文件');
      return;
    }
    if (pass.length < 6) {
      setState(() => _err = '请输入导出时设置的至少 6 位解密口令');
      return;
    }
    setState(() {
      _busy = true;
      _err = null;
      _previewResult = null;
    });
    final res = await ref.read(appProvider.notifier).previewEncryptedBackup(path, pass);
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (res['ok'] == true) {
        _previewResult = res;
      } else {
        _err = res['error']?.toString() ?? '解密或校验失败';
      }
    });
  }

  Future<void> _confirmRestore() async {
    if (_busy || _previewResult == null || _previewResult!['integrityOk'] != true) return;
    final path = _selectedBackupPath;
    final pass = _restorePassCtrl.text.trim();
    if (path == null || path.isEmpty || pass.length < 6) return;
    setState(() {
      _busy = true;
      _err = null;
    });
    final res = await ref.read(appProvider.notifier).restoreEncryptedBackup(path, pass);
    if (!mounted) return;
    setState(() => _busy = false);
    if (res['ok'] == true) {
      Navigator.of(context).pop();
    } else {
      setState(() => _err = res['error']?.toString() ?? '恢复失败');
    }
  }

  @override
  Widget build(BuildContext context) {
    final st = GrassBagTokens.of(context);
    final tier = ref.watch(appProvider.select((s) => s.glassTier));
    final kernel = ref.watch(appProvider.select((s) => s.kernel));
    final skippedItems = (_exportResult?['skippedFiles'] as List?)
            ?.whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList(growable: false) ??
        const <Map<String, dynamic>>[];

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GrassBagSegmentedControl(
          labels: const ['加密导出', '校验恢复'],
          selectedIndex: _tab,
          tier: tier,
          height: 36,
          onSelected: (i) => setState(() {
            _tab = i;
            _err = null;
          }),
        ),
        const SizedBox(height: 12),
        GrassBagDirectionalTabSwitcher(
          direction: _tab == 0 ? -1 : 1,
          duration: const Duration(milliseconds: 180),
          child: KeyedSubtree(
            key: ValueKey('backup-tab-$_tab'),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (_tab == 0) ...[
                  GrassBagTextField(
                    controller: _passCtrl,
                    obscureText: _obscure,
                    autofocus: true,
                    insideGlass: true,
                    textInputAction: TextInputAction.next,
                    placeholder: '输入至少 6 位加密口令…',
                    fontSize: 14,
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                    hasError: _err != null,
                    suffix: GrassBagSpringTap(
                      pressedScale: 0.88,
                      enablePointerGlow: false,
                      haptic: true,
                      onTap: () => setState(() => _obscure = !_obscure),
                      child: SizedBox(
                        width: 36,
                        height: 36,
                        child: Center(
                          child: Icon(
                            _obscure ? CupertinoIcons.eye : CupertinoIcons.eye_slash,
                            size: 17,
                            color: st.text3,
                          ),
                        ),
                      ),
                    ),
                    onChanged: (_) {
                      if (_err != null) setState(() => _err = null);
                    },
                    onSubmitted: (_) => _confirmFocus.requestFocus(),
                  ),
                  const SizedBox(height: 10),
                  GrassBagTextField(
                    controller: _confirmCtrl,
                    focusNode: _confirmFocus,
                    obscureText: _obscure,
                    insideGlass: true,
                    textInputAction: TextInputAction.done,
                    placeholder: '再次输入口令以防输错…',
                    fontSize: 14,
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                    hasError: _err != null,
                    onChanged: (_) {
                      if (_err != null) setState(() => _err = null);
                    },
                    onSubmitted: (_) => unawaited(_submitExport()),
                  ),
                  if (_exportResult != null) ...[
                    const SizedBox(height: 10),
                    GrassBagFresnelGlassSurface(
                      borderRadius: 14,
                      innerWell: true,
                      padding: const EdgeInsets.all(11),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '已归档 ${_exportResult!['includedCount']} 个文件'
                            '${((_exportResult!['skippedCount'] as num?)?.toInt() ?? 0) > 0 ? ' · 跳过 ${_exportResult!['skippedCount']} 项' : ' · 零遗漏'}',
                            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: st.text),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            '保存位置（应用专属下载目录）：${_exportResult!['path']}',
                            style: TextStyle(fontSize: 11, color: st.text3),
                          ),
                          if (skippedItems.isNotEmpty) ...[
                            const SizedBox(height: 6),
                            Text(
                              '被跳过条目（超限/非普通文件）：',
                              style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: st.warn),
                            ),
                            for (final item in skippedItems.take(5))
                              Text(
                                '• ${item['path']} (${item['reason']})',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 11, color: st.text2),
                              ),
                          ],
                          const SizedBox(height: 8),
                          GrassBagSecondaryGlassButton(
                            label: '分享 / 另存到系统目录或云盘',
                            icon: CupertinoIcons.share,
                            height: 40,
                            tier: tier,
                            insideGlass: true,
                            onTap: _shareExportedFile,
                          ),
                        ],
                      ),
                    ),
                  ],
                  if (_err != null) ...[
                    const SizedBox(height: 6),
                    Text(_err!, style: TextStyle(fontSize: 12, color: st.err)),
                  ],
                  const SizedBox(height: 12),
                  GrassBagPrimaryGlassButton(
                    label: _busy ? '正在校验与加密归档…' : '立即加密归档',
                    tier: tier,
                    insideGlass: true,
                    enabled: !_busy,
                    onTap: () => unawaited(_submitExport()),
                  ),
                ] else ...[
                  if (_backups.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      child: Text(
                        '应用下载目录暂无 .gbag.enc 加密备份，请先在「加密导出」中创建备份。',
                        style: TextStyle(fontSize: 12.5, color: st.text3),
                      ),
                    )
                  else ...[
                    for (final b in _backups)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: GrassBagSpringTap(
                          haptic: true,
                          onTap: () => setState(() {
                            _selectedBackupPath = b['path']?.toString();
                            _previewResult = null;
                            _err = null;
                          }),
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(minHeight: 44),
                            child: GrassBagFresnelGlassSurface(
                              borderRadius: 12,
                              innerWell: true,
                              interactive: true,
                              tintColor: _selectedBackupPath == b['path']?.toString()
                                  ? st.primarySoft
                                  : null,
                              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                              child: Row(
                                children: [
                                  Icon(
                                    _selectedBackupPath == b['path']?.toString()
                                        ? CupertinoIcons.checkmark_circle_fill
                                        : CupertinoIcons.doc_fill,
                                    size: 16,
                                    color: _selectedBackupPath == b['path']?.toString()
                                        ? st.primary
                                        : st.text3,
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      b['filename']?.toString() ?? '',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: st.text),
                                    ),
                                  ),
                                  Text(
                                    '${(((b['bytes'] as num?)?.toInt() ?? 0) / 1024).toStringAsFixed(1)} KB',
                                    style: TextStyle(fontSize: 11, color: st.text3),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    const SizedBox(height: 6),
                    GrassBagTextField(
                      controller: _restorePassCtrl,
                      obscureText: _obscure,
                      insideGlass: true,
                      placeholder: '输入该备份的解密口令…',
                      fontSize: 14,
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                      textInputAction: TextInputAction.done,
                      hasError: _err != null,
                      suffix: GrassBagSpringTap(
                        pressedScale: 0.88,
                        enablePointerGlow: false,
                        haptic: true,
                        onTap: () => setState(() => _obscure = !_obscure),
                        child: SizedBox(
                          width: 36,
                          height: 36,
                          child: Center(
                            child: Icon(
                              _obscure ? CupertinoIcons.eye : CupertinoIcons.eye_slash,
                              size: 17,
                              color: st.text3,
                            ),
                          ),
                        ),
                      ),
                      onChanged: (_) {
                        if (_err != null || _previewResult != null) {
                          setState(() {
                            _err = null;
                            _previewResult = null;
                          });
                        }
                      },
                      onSubmitted: (_) {
                        if (!_busy) unawaited(_previewSelectedBackup());
                      },
                    ),
                    if (_previewResult != null) ...[
                      const SizedBox(height: 8),
                      GrassBagFresnelGlassSurface(
                        borderRadius: 14,
                        innerWell: true,
                        tintColor: _previewResult!['integrityOk'] == true ? st.okSoft : st.errSoft,
                        padding: const EdgeInsets.all(11),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              _previewResult!['integrityOk'] == true
                                  ? 'SHA-256 完整性校验通过 · 可恢复 ${_previewResult!['includedCount']} 个文件'
                                  : '完整性校验失败，已禁止恢复！',
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                                color: _previewResult!['integrityOk'] == true ? st.ok : st.err,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              '范围：${_previewResult!['scope']} · 解压体积 ${(((_previewResult!['totalBytes'] as num?)?.toInt() ?? 0) / 1024).toStringAsFixed(1)} KB',
                              style: TextStyle(fontSize: 11, color: st.text2),
                            ),
                          ],
                        ),
                      ),
                    ],
                    if (_err != null) ...[
                      const SizedBox(height: 6),
                      Text(_err!, style: TextStyle(fontSize: 12, color: st.err)),
                    ],
                    const SizedBox(height: 12),
                    if (_previewResult == null || _previewResult!['integrityOk'] != true)
                      GrassBagPrimaryGlassButton(
                        label: _busy ? '正在解密校验…' : '解密预览并校验完整性',
                        tier: tier,
                        insideGlass: true,
                        enabled: !_busy,
                        onTap: () => unawaited(_previewSelectedBackup()),
                      )
                    else
                      GrassBagSecondaryGlassButton(
                        label: _busy ? '正在恢复并重启引擎…' : '确认覆盖恢复 ${kernel.configDirName} 数据',
                        icon: CupertinoIcons.exclamationmark_triangle_fill,
                        tier: tier,
                        insideGlass: true,
                        destructive: true,
                        enabled: !_busy,
                        onTap: () async {
                          final ok = await showGrassBagConfirmDialog(
                            context,
                            title: '覆盖当前 ${kernel.configDirName} 数据并恢复？',
                            message: '此操作会用所选备份覆盖本机 ${kernel.containerConfigDirPath} 内的配置与历史记录并重启引擎，无法撤销。',
                            confirmLabel: '确认覆盖恢复',
                            isDestructive: true,
                          );
                          if (ok && mounted) {
                            unawaited(_confirmRestore());
                          }
                        },
                      ),
                  ],
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _HostTokenSheetBody extends ConsumerStatefulWidget {
  const _HostTokenSheetBody({required this.host});
  final ManagedHost host;

  @override
  ConsumerState<_HostTokenSheetBody> createState() => _HostTokenSheetBodyState();
}

class _HostTokenSheetBodyState extends ConsumerState<_HostTokenSheetBody> {
  late final TextEditingController _tokenCtrl;
  bool _obscureToken = true;
  bool _saving = false;
  String? _err;

  @override
  void initState() {
    super.initState();
    _tokenCtrl = TextEditingController(text: widget.host.token ?? '');
  }

  @override
  void dispose() {
    _tokenCtrl.dispose();
    super.dispose();
  }

  static bool _looksLikePlainUrl(String value) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) return false;
    return RegExp(r'(?:https?|wss?)://', caseSensitive: false).hasMatch(trimmed);
  }

  Future<void> _pasteToken() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (!mounted) return;
    final raw = data?.text?.trim() ?? '';
    if (raw.isEmpty) return;
    final parsed = parseRemoteHostInput(raw);
    if (parsed?.token != null && parsed!.token!.isNotEmpty) {
      setState(() {
        _err = null;
        _tokenCtrl.text = raw;
      });
      return;
    }
    if (_looksLikePlainUrl(raw)) {
      setState(() {
        _err = '该链接未包含 ?token=... 令牌，请复制带完整 token 的启动链接或直接粘贴纯 Token';
      });
      return;
    }
    setState(() {
      _err = null;
      _tokenCtrl.text = raw;
    });
  }

  Future<void> _save() async {
    if (_saving) return;
    final raw = _tokenCtrl.text.trim();
    final existingToken = (widget.host.token ?? '').trim();
    // Never wipe a saved 30-day session cookie if the user merely opened & closed an empty token sheet!
    if (raw.isEmpty && existingToken.isEmpty) {
      Navigator.of(context).pop();
      return;
    }
    if (raw.isEmpty && existingToken.isNotEmpty) {
      final ok = await showGrassBagConfirmDialog(
        context,
        title: '清空保存的访问令牌？',
        message: widget.host.hasSavedCookie
            ? '清空令牌后将保留已保存的 30 天免密 Cookie；如需彻底退出授权可从主机菜单清除凭证。'
            : '清空后重连该主机将需要重新扫码、粘贴链接或网页登录。',
        confirmLabel: '清空令牌',
        isDestructive: true,
      );
      if (!ok || !mounted) return;
      setState(() => _saving = true);
      try {
        await ref.read(appProvider.notifier).updateHostToken(
              widget.host.id,
              '',
              clearSessionCookie: false,
            );
        if (mounted) Navigator.of(context).pop();
      } finally {
        if (mounted) setState(() => _saving = false);
      }
      return;
    }
    final parsed = parseRemoteHostInput(raw);
    final hasValidToken = parsed?.token != null && parsed!.token!.isNotEmpty;
    if (!hasValidToken && _looksLikePlainUrl(raw)) {
      setState(() {
        _err = '检测到普通网址（缺少 ?token=... 参数），请粘贴包含 token 的启动链接或纯令牌字符串';
      });
      return;
    }
    setState(() {
      _saving = true;
      _err = null;
    });
    try {
      await ref.read(appProvider.notifier).updateHostToken(
            widget.host.id,
            raw,
            awaitConnect: true,
          );
      if (!mounted) return;
      final latest =
          ref.read(appProvider).hosts.where((h) => h.id == widget.host.id).firstOrNull;
      if (latest != null && latest.isConnectedUsable) {
        Navigator.of(context).pop();
      } else {
        setState(() {
          final errMsg = latest?.lastError?.trim();
          _err = (errMsg != null && errMsg.isNotEmpty)
              ? errMsg
              : '令牌验证未通过或主机不可达，请检查令牌是否正确';
        });
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final tier = ref.watch(appProvider.select((s) => s.glassTier));
    final kernel = ref.watch(appProvider.select((s) => s.kernel));
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GrassBagTextField(
          controller: _tokenCtrl,
          autofocus: true,
          insideGlass: true,
          monospace: true,
          obscureText: _obscureToken,
          hasError: _err != null,
          placeholder: '粘贴 ${kernel.cliWebCommand}: http://.../?token=... 或纯 Token（留空清空）',
          fontSize: 13.5,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          suffix: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => setState(() => _obscureToken = !_obscureToken),
            child: SizedBox(
              width: 34,
              height: 34,
              child: Center(
                child: Icon(
                  _obscureToken ? CupertinoIcons.eye : CupertinoIcons.eye_slash,
                  size: 15,
                  color: t.text3,
                ),
              ),
            ),
          ),
          onChanged: (_) {
            setState(() => _err = null);
          },
          onSubmitted: (_) => unawaited(_save()),
        ),
        if (_err != null) ...[
          const SizedBox(height: 6),
          Text(_err!, style: TextStyle(fontSize: 12, color: t.err)),
        ],
        const SizedBox(height: 10),
        GrassBagSecondaryGlassButton(
          label: '从剪贴板智能粘贴并提取 Token',
          icon: CupertinoIcons.doc_on_clipboard,
          height: 36,
          tier: tier,
          insideGlass: true,
          accentForeground: true,
          onTap: _pasteToken,
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: GrassBagSecondaryGlassButton(
                label: '取消',
                tier: tier,
                insideGlass: true,
                onTap: () => Navigator.of(context).pop(),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: GrassBagPrimaryGlassButton(
                label: _saving
                    ? '验证中…'
                    : (_tokenCtrl.text.trim().isEmpty &&
                            (widget.host.token ?? '').trim().isNotEmpty
                        ? '清空令牌'
                        : '保存并连接'),
                icon: CupertinoIcons.checkmark_alt,
                tier: tier,
                insideGlass: true,
                enabled: !_saving,
                onTap: _saving ? null : () => unawaited(_save()),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

class _InstallHelperSheetBody extends ConsumerStatefulWidget {
  const _InstallHelperSheetBody({required this.host});
  final ManagedHost host;

  @override
  ConsumerState<_InstallHelperSheetBody> createState() => _InstallHelperSheetBodyState();
}

class _InstallHelperSheetBodyState extends ConsumerState<_InstallHelperSheetBody> {
  final TextEditingController _specCtrl =
      TextEditingController(text: kOfficialGbridgeAcceleratedUrl);

  @override
  void dispose() {
    _specCtrl.dispose();
    super.dispose();
  }

  void _install() {
    final spec = _specCtrl.text.trim();
    Navigator.of(context).pop();
    ref.read(appProvider.notifier).installHelperOnHost(
          widget.host.id,
          packageSpec: spec.isEmpty ? kOfficialGbridgeAcceleratedUrl : spec,
        );
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final tier = ref.watch(appProvider.select((s) => s.glassTier));
    final curSpec = _specCtrl.text.trim();
    final presets = <(String, String)>[
      ('国内加速源（推荐）', kOfficialGbridgeInstallSpecs[0]),
      ('备用加速源', kOfficialGbridgeInstallSpecs[1]),
      ('GitHub 直连', kOfficialGbridgeDirectUrl),
    ];

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '安装官方连接助手包（~91KB），提供扫码配对与断线续传；失败不影响直连。',
          style: TextStyle(fontSize: 12, height: 1.45, color: t.text2),
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final (label, url) in presets)
              GrassBagFilterChip(
                label: label,
                selected: curSpec == url,
                onTap: () => setState(() => _specCtrl.text = url),
              ),
          ],
        ),
        const SizedBox(height: 10),
        GrassBagTextField(
          controller: _specCtrl,
          insideGlass: true,
          monospace: true,
          placeholder: '官方 .tgz 加速地址或远程本地路径',
          fontSize: 12.5,
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
          onChanged: (_) => setState(() {}),
          onSubmitted: (_) => _install(),
        ),
        const SizedBox(height: 14),
        Row(
          children: [
            Expanded(
              child: GrassBagSecondaryGlassButton(
                label: '取消',
                tier: tier,
                insideGlass: true,
                onTap: () => Navigator.of(context).pop(),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: GrassBagPrimaryGlassButton(
                label: '加速远程安装',
                icon: CupertinoIcons.arrow_down_circle_fill,
                tier: tier,
                insideGlass: true,
                onTap: _install,
              ),
            ),
          ],
        ),
      ],
    );
  }
}

class _HostEditSheetBody extends ConsumerStatefulWidget {
  const _HostEditSheetBody({required this.host});
  final ManagedHost host;

  @override
  ConsumerState<_HostEditSheetBody> createState() => _HostEditSheetBodyState();
}

class _HostEditSheetBodyState extends ConsumerState<_HostEditSheetBody> {
  late final TextEditingController _nameCtrl;
  late final TextEditingController _addrCtrl;
  final _addrFocus = FocusNode();
  String? _err;

  @override
  void initState() {
    super.initState();
    _nameCtrl = TextEditingController(text: widget.host.name);
    _addrCtrl = TextEditingController(text: widget.host.address);
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _addrCtrl.dispose();
    _addrFocus.dispose();
    super.dispose();
  }

  void _save() {
    final addr = _addrCtrl.text.trim();
    if (addr.isEmpty) {
      setState(() => _err = '请输入有效的主机地址');
      return;
    }
    final parsed = parseRemoteHostInput(addr);
    if (parsed == null) {
      setState(() => _err = '主机地址格式无效，请输入 IP、域名或 http(s)://主机:端口');
      return;
    }
    final parsedUri = Uri.tryParse(parsed.address);
    if (parsedUri != null) {
      final selfMsg = ref.read(appProvider.notifier).selfDeviceGuidanceForUri(parsedUri);
      if (selfMsg != null) {
        setState(() => _err = selfMsg);
        return;
      }
    }
    Navigator.of(context).pop();
    ref.read(appProvider.notifier).updateHostDetails(
          widget.host.id,
          name: _nameCtrl.text.trim(),
          address: addr,
        );
  }

  @override
  Widget build(BuildContext context) {
    final st = GrassBagTokens.of(context);
    final tier = ref.watch(appProvider.select((s) => s.glassTier));
    final kernel = ref.watch(appProvider.select((s) => s.kernel));
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GrassBagTextField(
          controller: _nameCtrl,
          insideGlass: true,
          textInputAction: TextInputAction.next,
          onSubmitted: (_) => _addrFocus.requestFocus(),
          placeholder: '主机显示名称',
          fontSize: 13.5,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        ),
        const SizedBox(height: 10),
        GrassBagTextField(
          controller: _addrCtrl,
          focusNode: _addrFocus,
          insideGlass: true,
          monospace: true,
          keyboardType: TextInputType.url,
          textInputAction: TextInputAction.done,
          placeholder: kernel.formatHostAddressPlaceholder(),
          fontSize: 13,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          hasError: _err != null,
          onChanged: (_) {
            if (_err != null) setState(() => _err = null);
          },
          onSubmitted: (_) => _save(),
        ),
        if (_err != null) ...[
          const SizedBox(height: 6),
          Text(_err!, style: TextStyle(fontSize: 12, color: st.err)),
        ],
        const SizedBox(height: 14),
        Row(
          children: [
            Expanded(
              child: GrassBagSecondaryGlassButton(
                label: '取消',
                tier: tier,
                insideGlass: true,
                onTap: () => Navigator.of(context).pop(),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: GrassBagPrimaryGlassButton(
                label: '保存修改',
                icon: CupertinoIcons.checkmark_alt,
                tier: tier,
                insideGlass: true,
                onTap: _save,
              ),
            ),
          ],
        ),
      ],
    );
  }
}

/// Isolated leaf consumer for 200ms-flushed engine logs so streaming logs NEVER
/// rebuild the entire Hosts, Local Detail, or Diagnostics settings screens.
class _EngineLogsConsole extends ConsumerWidget {
  const _EngineLogsConsole({
    required this.showSummaryWhenEmpty,
    this.maxLines = 12,
    this.topSpacing = 0,
    this.headerPrefix = '引擎实时日志',
    this.forceLocal = false,
  });

  final bool showSummaryWhenEmpty;
  final int maxLines;
  final double topSpacing;
  final String headerPrefix;
  final bool forceLocal;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final slice = ref.watch(
      appProvider.select(
        (s) => (
          kernel: s.kernel,
          logs: s.engineLogs,
          activeHostId: s.activeHostId,
          activeHostName: s.activeHost.name,
          activeHostIsLocal: s.activeHost.isLocal,
          activeHostDshVersion: s.activeHost.dshVersion,
          activeHostContainerVersion: s.activeHost.containerVersion,
          connectionPhase: s.connectionPhase,
          namespacesCount: s.effectiveDshNamespaces.length,
          activeSlot: s.nativeRuntimeStatus.activeSlot,
        ),
      ),
    );
    final logs = slice.logs;
    if (logs.isEmpty && !showSummaryWhenEmpty) return const SizedBox.shrink();
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final visible = logs.length > maxLines ? logs.sublist(logs.length - maxLines) : logs;
    final showLocalSlot = forceLocal || slice.activeHostIsLocal;
    final slotTag = showLocalSlot && slice.activeSlot.isNotEmpty ? ' (${slice.activeSlot})' : '';
    final canRefresh = forceLocal || slice.activeHostIsLocal;

    final consoleTier = resolveAmbientGlassTier(context);
    final consoleBox = ClipRSuperellipse(
      borderRadius: BorderRadius.circular(20),
      child: Container(
        decoration: ShapeDecoration(
          color: t.codeBg,
          shape: RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(20),
            side: consoleTier == GrassBagGlassTier.solid
                ? BorderSide(
                    color: t.isDark ? Colors.white.withValues(alpha: 0.08) : t.sep,
                    width: 0.65,
                  )
                : BorderSide.none,
          ),
        ),
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    logs.isEmpty
                        ? '引擎与通道状态摘要'
                        : '$headerPrefix (${logs.length})',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: t.text2,
                    ),
                  ),
                ),
                if (logs.length > maxLines) ...[
                  GrassBagSpringTap(
                    enablePointerGlow: false,
                    haptic: true,
                    onTap: () {
                      final fullContent = logs.join('\n');
                      showGrassBagSheet<void>(
                        context,
                        title: '$headerPrefix（共 ${logs.length} 行）',
                        subtitle: '可长按选取或一键复制完整引擎日志',
                        icon: CupertinoIcons.doc_plaintext,
                        expandable: true,
                        bodyBuilder: (sheetCtx) {
                          final st = GrassBagTokens.of(sheetCtx);
                          final sheetTier = ProviderScope.containerOf(sheetCtx, listen: false)
                              .read(appProvider)
                              .glassTier;
                          final metrics = GrassBagSheetMetrics.maybeOf(sheetCtx);
                          final maxH = (metrics != null && metrics.expanded)
                              ? math.max(360.0, metrics.maxBodyHeight - 96.0)
                              : 360.0;
                          return Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              GrassBagFresnelGlassSurface(
                                borderRadius: 16,
                                innerWell: true,
                                tintColor: st.codeBg,
                                padding: const EdgeInsets.all(12),
                                child: ConstrainedBox(
                                  constraints: BoxConstraints(maxHeight: maxH),
                                  child: SingleChildScrollView(
                                    physics: const BouncingScrollPhysics(),
                                    child: SelectableText(
                                      fullContent,
                                      contextMenuBuilder: buildGrassBagEditableContextMenu,
                                      style: TextStyle(
                                        fontFamily: 'monospace',
                                        fontSize: 11.2,
                                        height: 1.48,
                                        color: st.codeFg,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(height: 12),
                              GrassBagSecondaryGlassButton(
                                label: '复制完整日志',
                                icon: CupertinoIcons.doc_on_doc,
                                tier: sheetTier,
                                insideGlass: true,
                                onTap: () {
                                  Clipboard.setData(ClipboardData(text: fullContent));
                                  Navigator.of(sheetCtx).pop();
                                  ctrl.showToast('已复制全部 ${logs.length} 行日志', tone: ToastTone.ok);
                                },
                              ),
                            ],
                          );
                        },
                      );
                    },
                    child: GrassBagFresnelGlassSurface(
                      isPill: true,
                      innerWell: true,
                      interactive: true,
                      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                      child: Text(
                        '展开完整日志',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: t.text2,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                ],
                GrassBagSpringTap(
                  enablePointerGlow: false,
                  haptic: true,
                  onTap: () {
                    final content = logs.isEmpty
                        ? '[engine] ${slice.activeHostName} · ${slice.kernel.kernelShortName} ${slice.activeHostDshVersion}$slotTag\n'
                            '[bridge] 通道状态：${slice.connectionPhase.name} · ${slice.namespacesCount} 组配置模块\n'
                            '[runtime] 环境：${slice.activeHostContainerVersion}'
                        : logs.join('\n');
                    Clipboard.setData(ClipboardData(text: content));
                    ctrl.showToast('已复制引擎日志到剪贴板', tone: ToastTone.ok);
                  },
                  child: GrassBagFresnelGlassSurface(
                    isPill: true,
                    innerWell: true,
                    interactive: true,
                    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                    child: Text(
                      '复制',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: t.text2,
                      ),
                    ),
                  ),
                ),
                if (canRefresh) ...[
                  const SizedBox(width: 6),
                  GrassBagSpringTap(
                    enablePointerGlow: false,
                    haptic: true,
                    onTap: () async {
                      await ctrl.refreshEngineLogs(forceLocal: forceLocal);
                      ctrl.showToast('已刷新引擎日志', tone: ToastTone.info);
                    },
                    child: GrassBagFresnelGlassSurface(
                      isPill: true,
                      innerWell: true,
                      interactive: true,
                      tintColor: t.primarySoft,
                      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                      child: Text(
                        '刷新',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: t.isDark
                              ? GrassBagTokens.resolve(t.accent, Brightness.dark).primaryHi
                              : t.primary,
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 8),
            if (logs.isEmpty) ...[
              Text(
                '[engine] ${slice.activeHostName} · ${slice.kernel.kernelShortName} ${slice.activeHostDshVersion}$slotTag',
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 11.5,
                  color: t.isDark ? const Color(0xFF5DD199) : t.ok,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                '[bridge] 通道状态：${slice.connectionPhase.name} · ${slice.namespacesCount} 组配置命名空间',
                style: TextStyle(fontFamily: 'monospace', fontSize: 11.5, color: t.codeFg),
              ),
              const SizedBox(height: 4),
              Text(
                '[runtime] 环境：${slice.activeHostContainerVersion}',
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 11.5,
                  color: t.text3,
                ),
              ),
            ] else
              SelectionArea(
                contextMenuBuilder: buildGrassBagSelectableContextMenu,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final line in visible)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 2.5),
                        child: Text(
                          line,
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 11,
                            color: line.contains('READY') || line.contains('200')
                                ? (t.isDark ? const Color(0xFF5DD199) : t.ok)
                                : (line.contains('ERROR') || line.contains('exited')
                                    ? (t.isDark ? const Color(0xFFF87171) : t.err)
                                    : t.codeFg),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    final card = RepaintBoundary(
      child: consoleTier == GrassBagGlassTier.solid
          ? consoleBox
          : CustomPaint(
              foregroundPainter: GrassBagFresnelRimPainter(
                isDark: t.isDark,
                borderRadius: 20,
                accent: t.isDark ? t.primaryHi : null,
                innerWell: true,
                frosted: consoleTier == GrassBagGlassTier.frosted,
                paintTopSheen: false,
                strokeWidth: 0.82,
              ),
              child: consoleBox,
            ),
    );
    return topSpacing > 0
        ? Padding(padding: EdgeInsets.only(top: topSpacing), child: card)
        : card;
  }
}

class _SmallPill extends StatelessWidget {
  const _SmallPill({required this.label, required this.bg, required this.fg});
  final String label;
  final Color bg;
  final Color fg;

  @override
  Widget build(BuildContext context) {
    return GrassBagFresnelGlassSurface(
      isPill: true,
      innerWell: true,
      tintColor: bg,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      child: Text(label, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: fg)),
    );
  }
}
