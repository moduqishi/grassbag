import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/ui_adapter.dart';
import '../common/feature_state_widgets.dart';
import '../common/grassbag_sheets.dart';
import '../web/official_web_page.dart';
import 'plugin_detail_page.dart';
import 'sdui_extensions_page.dart';

class PluginsCenterPage extends ConsumerStatefulWidget {
  const PluginsCenterPage({super.key});

  @override
  ConsumerState<PluginsCenterPage> createState() => _PluginsCenterPageState();
}

class _PluginsCenterPageState extends ConsumerState<PluginsCenterPage> {
  int _tab = 0; // 0: 已安装, 1: 市场, 2: 动态模块
  String _installedQuery = '';
  String _installedFilter = 'all'; // all | ui | third_party | official | enabled
  bool _showMoreOptional = false;

  String _marketQuery = '';
  String? _marketCategory;
  String _marketSort = 'auto'; // auto | relevance | index
  bool _initialMarketLoaded = false;
  int _marketReqSeq = 0;

  final TextEditingController _installedSearchCtrl = TextEditingController();
  final TextEditingController _marketSearchCtrl = TextEditingController();
  final Set<String> _busyPluginIds = <String>{};
  bool _initialLoading = false;
  Timer? _filterTimer;
  Timer? _searchTimer;

  @override
  void initState() {
    super.initState();
    final initState = ref.read(appProvider);
    if (initState.plugins.where((p) => !p.isHiddenCoreFor(initState.kernel)).isEmpty &&
        initState.connectionPhase == ConnectionPhase.connected) {
      _initialLoading = true;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      try {
        await ref.read(appProvider.notifier).refreshPluginsAndCordis(silent: true);
      } finally {
        if (mounted && _initialLoading) setState(() => _initialLoading = false);
      }
    });
  }

  @override
  void dispose() {
    _filterTimer?.cancel();
    _searchTimer?.cancel();
    _installedSearchCtrl.dispose();
    _marketSearchCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadMarketWithIndexes({String? query}) async {
    final ctrl = ref.read(appProvider.notifier);
    if (ref.read(appProvider).marketIndexes.isEmpty) {
      await ctrl.loadPluginMarketIndexes(silent: true);
      if (!mounted) return;
    } else {
      unawaited(ctrl.loadPluginMarketIndexes(silent: true));
    }
    await _runMarketSearch(query ?? _marketQuery);
  }

  Future<void> _runMarketSearch(
    String query, {
    String? indexUrl,
    String? category,
    bool clearCategory = false,
    String? sortKind,
    int offset = 0,
    bool append = false,
  }) async {
    final normalized = query.trim();
    final nextCat = clearCategory ? null : (category ?? _marketCategory);
    final nextSort = sortKind ?? _marketSort;
    final seq = ++_marketReqSeq;
    if (mounted) {
      setState(() {
        _marketCategory = nextCat;
        _marketSort = nextSort;
      });
    }
    await ref.read(appProvider.notifier).searchPluginMarket(
          normalized,
          indexUrl: indexUrl,
          category: nextCat,
          sortKind: nextSort,
          offset: offset,
          append: append,
        );
    if (!mounted || seq != _marketReqSeq) return;
  }

  void _openCustomInstallSheet(BuildContext context) {
    showGrassBagSheet<void>(
      context,
      title: '安装插件',
      subtitle: '支持 npm 包名、Git 地址、本地目录或 .tgz',
      icon: CupertinoIcons.cloud_download_fill,
      preferredHeight: 540,
      bodyBuilder: (sheetCtx) => const _CustomInstallPluginBody(),
    );
  }

  void _openPluginInventorySheet(BuildContext context) {
    showGrassBagSheet<void>(
      context,
      title: '运行时插件清单',
      subtitle: '当前主机已加载模块',
      icon: CupertinoIcons.list_bullet_indent,
      preferredHeight: 540,
      bodyBuilder: (sheetCtx) => const _PluginInventorySheetBody(),
    );
  }

  void _openMarketIndexesSheet(BuildContext context) {
    showGrassBagSheet<void>(
      context,
      title: '插件市场索引源',
      subtitle: '配置市场索引 JSON 地址',
      icon: CupertinoIcons.globe,
      preferredHeight: 460,
      bodyBuilder: (sheetCtx) => _MarketIndexesSheetBody(
        onSaved: () => unawaited(_runMarketSearch(_marketQuery, clearCategory: true)),
      ),
    );
  }

  void _openMarketDetailSheet(BuildContext context, PluginMarketEntry entry) {
    showGrassBagSheet<void>(
      context,
      title: entry.displayName,
      subtitle: '${entry.name} · v${entry.version}',
      icon: CupertinoIcons.cube_box_fill,
      preferredHeight: 620,
      bodyBuilder: (sheetCtx) => _MarketPluginDetailSheetBody(entry: entry),
    );
  }

  void _openPluginDetail(BuildContext context, PluginItem plugin) {
    Navigator.of(context).push(
      GrassBagPageRoute<void>(
        builder: (_) => PluginDetailPage(pluginId: plugin.id, initialPlugin: plugin),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<String>(appProvider.select((s) => s.activeHostId), (prev, next) {
      if (prev != null && prev != next && mounted) {
        _filterTimer?.cancel();
        _searchTimer?.cancel();
        _marketSearchCtrl.clear();
        _installedSearchCtrl.clear();
        final connected = ref.read(appProvider).connectionPhase == ConnectionPhase.connected;
        setState(() {
          _marketQuery = '';
          _installedQuery = '';
          _marketCategory = null;
          _initialMarketLoaded = _tab == 1 && connected;
        });
        unawaited(ref.read(appProvider.notifier).refreshPluginsAndCordis(silent: true));
        if (_tab == 1 && connected) {
          unawaited(_loadMarketWithIndexes(query: ''));
        }
      }
    });
    ref.listen<ConnectionPhase>(appProvider.select((s) => s.connectionPhase), (prev, next) {
      if (next == ConnectionPhase.connected && mounted) {
        final s = ref.read(appProvider);
        if (_tab == 1 && (s.marketError != null || (s.marketPlugins.isEmpty && !s.searchingMarket))) {
          _initialMarketLoaded = true;
          unawaited(_loadMarketWithIndexes(query: _marketQuery));
        } else if (s.plugins.isEmpty) {
          unawaited(ref.read(appProvider.notifier).refreshPluginsAndCordis(silent: true));
        }
      }
    });

    ref.watch(
      appProvider.select(
        (s) => (
          plugins: s.plugins,
          dynamicCount: s.dynamicCordis.length,
          activeInstallRequestId: s.activeInstallRequestId,
          activeInstallState: s.activeInstallState,
          activeInstallLogCount: s.activeInstallLogs.length,
          pendingBuildCount: s.pendingBuildPackages.length,
          tabPayload: switch (_tab) {
            0 => (s.plugins, s.sduiSurfaces, s.dshNamespaces),
            1 => (
                s.marketPlugins,
                s.searchingMarket,
                s.marketError,
                s.marketIndexes,
                s.activeMarketIndexUrl,
                s.marketCategories,
                s.marketNextOffset,
              ),
            _ => s.dynamicCordis,
          },
          glassTier: s.glassTier,
          connectionPhase: s.connectionPhase,
          isLocalHost: s.activeHost.isLocal,
          activeHostName: s.activeHost.name,
        ),
      ),
    );
    final state = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final metrics = GbViewportMetrics.of(context);
    final topPad = metrics.effectiveTopInset;
    final botPad = metrics.bottomSafeInset;
    final isWide = MediaQuery.sizeOf(context).width >= 760;

    final visiblePlugins = state.plugins.where((p) => !p.isHiddenCoreFor(state.kernel)).toList(growable: false);
    final installedCount = visiblePlugins.where((p) => p.installed).length;
    final enabledCount = visiblePlugins.where((p) => p.installed && p.enabled).length;
    final uiPluginCount = visiblePlugins.where((p) => p.installed && p.enabled && p.hasInteractiveUi).length;

    return GrassBagGlassPage(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: GrassBagScrollProgressHost(
          builder: (context, scrollProgress) => Stack(
            children: [
              Positioned.fill(
              child: Center(
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: isWide ? 740 : double.infinity),
                  child: RefreshIndicator.adaptive(
                    edgeOffset: topPad + 74,
                    onRefresh: () async {
                      if (_tab == 1) {
                        await ctrl.loadPluginMarketIndexes(silent: true);
                        await _runMarketSearch(_marketQuery);
                      } else {
                        await ctrl.refreshPluginsAndCordis(silent: true);
                      }
                    },
                    child: CustomScrollView(
                      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                      physics: const BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics()),
                      slivers: [
                        SliverPadding(
                          padding: EdgeInsets.fromLTRB(16, topPad + 76, 16, 44 + botPad),
                          sliver: SliverMainAxisGroup(
                            slivers: [
                              SliverToBoxAdapter(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  children: [
                                    if (state.connectionPhase != ConnectionPhase.connected) ...[
                                      GrassBagStatusBanner(
                                        tone: GrassBagBannerTone.warn,
                                        icon: CupertinoIcons.wifi_exclamationmark,
                                        title: '未连接主机',
                                        message: '插件详情、市场安装与有界面插件均运行在已连接主机上。',
                                        borderRadius: 18,
                                        padding: const EdgeInsets.all(12),
                                        trailing: GrassBagSecondaryGlassButton(
                                          label: '重试连接',
                                          height: 30,
                                          padding: const EdgeInsets.symmetric(horizontal: 10),
                                          tier: state.glassTier,
                                          insideGlass: true,
                                          accentForeground: true,
                                          onTap: () => unawaited(ctrl.probeAndRefreshHost(state.activeHostId)),
                                        ),
                                      ),
                                      const SizedBox(height: 12),
                                    ],
                                    GrassBagSegmentedControl(
                                      labels: [
                                        '已安装 ($installedCount)',
                                        '插件市场',
                                        '动态模块 (${state.dynamicCordis.length})',
                                      ],
                                      selectedIndex: _tab,
                                      tier: state.glassTier,
                                      onSelected: (i) {
                                        setState(() => _tab = i);
                                        if (i == 1 &&
                                            !_initialMarketLoaded &&
                                            state.connectionPhase == ConnectionPhase.connected &&
                                            state.marketPlugins.isEmpty &&
                                            !state.searchingMarket) {
                                          _initialMarketLoaded = true;
                                          unawaited(_loadMarketWithIndexes(query: _marketQuery));
                                        }
                                      },
                                    ),
                                    const SizedBox(height: 14),
                                  ],
                                ),
                              ),
                              if (_tab == 0)
                                SliverToBoxAdapter(
                                  child: _buildInstalled(context, state, ctrl, t, visiblePlugins),
                                )
                              else if (_tab == 1)
                                ..._buildMarketSlivers(context, state, ctrl, t)
                              else
                                ..._buildDynamicCordisSlivers(context, state, ctrl, t),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: GrassBagUnifiedHeader(
                title: '插件与市场',
                subtitle: uiPluginCount > 0
                    ? '$enabledCount 已启用 · $uiPluginCount 个带界面'
                    : '$enabledCount 个已启用',
                tier: state.glassTier,
                scrollProgressListenable: scrollProgress,
                onBack: () => Navigator.of(context).pop(),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    GrassBagGlassCircleButton(
                      icon: CupertinoIcons.list_bullet_indent,
                      tooltip: '运行时插件清单',
                      tier: state.glassTier,
                      useOwnLayer: false,
                      onTap: () => _openPluginInventorySheet(context),
                    ),
                    const SizedBox(width: 6),
                    GrassBagGlassCircleButton(
                      icon: CupertinoIcons.refresh,
                      tooltip: _tab == 1 ? '刷新插件市场' : '刷新插件列表',
                      tier: state.glassTier,
                      useOwnLayer: false,
                      onTap: () {
                        if (_tab == 1) {
                          unawaited(_loadMarketWithIndexes(query: _marketQuery));
                        } else {
                          unawaited(ctrl.refreshPluginsAndCordis());
                        }
                      },
                    ),
                    const SizedBox(width: 6),
                    GrassBagGlassCircleButton(
                      icon: CupertinoIcons.add,
                      tooltip: '安装自定义插件',
                      tier: state.glassTier,
                      useOwnLayer: false,
                      onTap: () {
                        if (!state.isDshConnected) {
                          ctrl.showToast('当前未连接主机，请先恢复连接后再安装插件', tone: ToastTone.warn);
                          return;
                        }
                        _openCustomInstallSheet(context);
                      },
                    ),
                  ],
                ),
              ),
            ),
            const GrassBagToastOverlay(bottomOffset: 28),
          ],
        ),
        ),
      ),
    );
  }

  // ---------------- TAB 0: INSTALLED (DESKTOP DSH PARITY) ----------------

  Widget _buildInstalled(
    BuildContext context,
    GrassBagAppState state,
    GrassBagController ctrl,
    GrassBagTokens t,
    List<PluginItem> visiblePlugins,
  ) {
    final uiEnabledPlugins = visiblePlugins
        .where((p) => p.installed && p.enabled && p.hasInteractiveUi)
        .toList(growable: false);
    final thirdPartyCount = visiblePlugins.where((p) => p.isThirdParty && p.installed).length;
    final officialCount = visiblePlugins.where((p) => p.official).length;

    final q = _installedQuery.trim().toLowerCase();
    final filtered = visiblePlugins.where((p) {
      if (q.isNotEmpty) {
        final hit = p.name.toLowerCase().contains(q) ||
            p.id.toLowerCase().contains(q) ||
            p.desc.toLowerCase().contains(q);
        if (!hit) return false;
      }
      return switch (_installedFilter) {
        'ui' => p.hasInteractiveUi,
        'third_party' => p.isThirdParty && p.installed,
        'official' => p.official,
        'enabled' => p.installed && p.enabled,
        _ => true,
      };
    }).toList(growable: false);

    final thirdPartyList = filtered.where((p) => p.isThirdParty && p.installed).toList(growable: false);
    final officialDefaultList = filtered.where((p) => p.official && p.listedByDefault).toList(growable: false);
    final moreList = filtered
        .where((p) => !p.listedByDefault && !(p.isThirdParty && p.installed))
        .toList(growable: false);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 1. Live Install Progress Card (if an install is running from installed/on-demand)
        if (state.activeInstallRequestId != null) ...[
          _buildLiveInstallCard(state, ctrl, t),
          const SizedBox(height: 12),
        ],

        // 2. Quick-launch strip for UI-bearing plugins & SDUI panels
        if (uiEnabledPlugins.isNotEmpty || state.sduiSurfaces.isNotEmpty) ...[
          _buildUiPluginsQuickLaunchStrip(context, state, uiEnabledPlugins, t),
          const SizedBox(height: 14),
        ],

        // 2.5. Automatic Plugin Update Control Bar
        _buildAutoUpdateControlBar(state, ctrl, t, visiblePlugins),
        const SizedBox(height: 12),

        // 3. Search & filter chips
        GrassBagGlassSearchBar(
          controller: _installedSearchCtrl,
          tier: state.glassTier,
          placeholder: '搜索已安装插件、包名或说明…',
          onChanged: (v) {
            _filterTimer?.cancel();
            if (v.isEmpty) {
              setState(() => _installedQuery = '');
              return;
            }
            _filterTimer = Timer(const Duration(milliseconds: 120), () {
              if (mounted) setState(() => _installedQuery = v);
            });
          },
        ),
        const SizedBox(height: 10),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          clipBehavior: Clip.none,
          physics: const BouncingScrollPhysics(),
          child: Row(
            children: [
              for (final chip in [
                ('all', '全部 (${visiblePlugins.length})'),
                ('ui', '有界面 (${visiblePlugins.where((p) => p.hasInteractiveUi).length})'),
                ('third_party', '第三方 ($thirdPartyCount)'),
                ('official', '官方扩展 ($officialCount)'),
                ('enabled', '已启用'),
              ]) ...[
                _FilterPill(
                  label: chip.$2,
                  selected: _installedFilter == chip.$1,
                  onTap: () => setState(() => _installedFilter = chip.$1),
                ),
                const SizedBox(width: 7),
              ],
            ],
          ),
        ),
        const SizedBox(height: 14),

        if (visiblePlugins.isEmpty && _initialLoading) ...[
          const GrassBagFeatureSkeletonList(
            preset: GrassBagFeatureSkeletonPreset.plugin,
          ),
        ] else if (filtered.isEmpty) ...[
          GrassBagFeatureEmptyCard(
            icon: CupertinoIcons.square_stack_3d_up,
            title: visiblePlugins.isEmpty ? '暂未发现可用插件' : '没有匹配的插件',
            subtitle: visiblePlugins.isEmpty
                ? '前往「插件市场」浏览并安装社区或官方扩展。'
                : '尝试清除筛选条件或切换搜索关键词。',
            actionLabel: visiblePlugins.isEmpty ? '浏览插件市场' : '清除筛选',
            actionIcon: visiblePlugins.isEmpty ? CupertinoIcons.bag : CupertinoIcons.clear_circled,
            primaryAction: visiblePlugins.isEmpty,
            tier: state.glassTier,
            onAction: () {
              if (visiblePlugins.isEmpty) {
                setState(() => _tab = 1);
                if (!_initialMarketLoaded &&
                    state.connectionPhase == ConnectionPhase.connected &&
                    state.marketPlugins.isEmpty &&
                    !state.searchingMarket) {
                  _initialMarketLoaded = true;
                  unawaited(_loadMarketWithIndexes(query: _marketQuery));
                }
              } else {
                _installedSearchCtrl.clear();
                setState(() {
                  _installedQuery = '';
                  _installedFilter = 'all';
                });
              }
            },
          ),
        ] else ...[
          // Section A: Third-party installed plugins (matching Desktop DSH top section)
          if (thirdPartyList.isNotEmpty) ...[
            GrassBagGroupedSection(
              header: '第三方插件 (${thirdPartyList.length})',
              dividerIndent: 64,
              children: [
                for (final p in thirdPartyList) _buildPluginListTile(context, state, ctrl, t, p),
              ],
            ),
            const SizedBox(height: 16),
          ],

          // Section B: Official optional extensions
          if (officialDefaultList.isNotEmpty) ...[
            GrassBagGroupedSection(
              header: '官方可选扩展 (${officialDefaultList.length})',
              dividerIndent: 64,
              children: [
                for (final p in officialDefaultList) _buildPluginListTile(context, state, ctrl, t, p),
              ],
            ),
            const SizedBox(height: 16),
          ],

          // Section C: More / experimental / unlisted bundles (collapsed by default)
          if (moreList.isNotEmpty) ...[
            GrassBagCard(
              borderRadius: 24,
              padding: const EdgeInsets.symmetric(vertical: 3),
              child: Column(
                children: [
                  GrassBagListTile(
                    leading: GrassBagSquircleIcon(
                      icon: CupertinoIcons.ellipsis_circle_fill,
                      color: t.text2,
                      size: 32,
                      iconSize: 16,
                    ),
                    title: Text(
                      '更多扩展与隐藏模块 (${moreList.length})',
                      style: TextStyle(fontWeight: FontWeight.w600, color: t.text),
                    ),
                    subtitle: Text(_showMoreOptional ? '点击收起' : '展开官方与实验性模块'),
                    trailing: Icon(
                      _showMoreOptional ? CupertinoIcons.chevron_up : CupertinoIcons.chevron_down,
                      size: 16,
                      color: t.text3,
                    ),
                    onTap: () => setState(() => _showMoreOptional = !_showMoreOptional),
                  ),
                  GrassBagSmoothDisclosure(
                    expanded: _showMoreOptional ||
                        _installedQuery.trim().isNotEmpty ||
                        _installedFilter != 'all',
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Divider(height: 0.5, color: t.sep),
                        for (int i = 0; i < moreList.length; i++) ...[
                          _buildPluginListTile(context, state, ctrl, t, moreList[i]),
                          if (i < moreList.length - 1)
                            Divider(height: 0.5, indent: 64, color: t.sep),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ],
    );
  }

  Widget _buildAutoUpdateControlBar(
    GrassBagAppState state,
    GrassBagController ctrl,
    GrassBagTokens t,
    List<PluginItem> visiblePlugins,
  ) {
    final updatableCount = visiblePlugins.where((p) => p.installed && p.updateAvailable).length +
        ((!state.activeHost.isLocal &&
                state.activeHost.helperUpdateAvailable &&
                !visiblePlugins.any((p) => state.kernel.bundles.isBridgePlugin(p.id) && p.updateAvailable))
            ? 1
            : 0);
    return GrassBagCard(
      borderRadius: 20,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      child: Row(
        children: [
          GrassBagSquircleIcon(
            icon: CupertinoIcons.arrow_2_circlepath_circle_fill,
            color: updatableCount > 0 ? t.primary : t.text2,
            size: 32,
            iconSize: 16,
            filled: updatableCount > 0,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  updatableCount > 0 ? '发现 $updatableCount 个插件更新' : '插件自动更新',
                  style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: t.text),
                ),
                Text(
                  state.activeHost.isLocal
                      ? '本机内置核心随 App 版本升级；第三方插件支持一键检查更新'
                      : (state.autoUpdatePlugins
                          ? '连接电脑空闲时自动检测并校验 SHA-256 热更新'
                          : '已关闭自动更新，可随时手动检查'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11.5, color: t.text3),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          if (updatableCount > 0)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: GrassBagPrimaryGlassButton(
                label: state.applyingPluginUpdates ? '更新中…' : '一键更新 ($updatableCount)',
                height: 30,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                tier: state.glassTier,
                insideGlass: true,
                enabled: !state.applyingPluginUpdates && state.isDshConnected,
                onTap: state.applyingPluginUpdates
                    ? null
                    : () => unawaited(ctrl.applyAllPluginUpdates()),
              ),
            )
          else
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: GrassBagSecondaryGlassButton(
                label: state.checkingPluginUpdates ? '检查中…' : '检查更新',
                height: 30,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                tier: state.glassTier,
                insideGlass: true,
                accentForeground: true,
                enabled: !state.checkingPluginUpdates && state.isDshConnected,
                onTap: state.checkingPluginUpdates
                    ? null
                    : () => unawaited(ctrl.checkPluginUpdates()),
              ),
            ),
          _FilterPill(
            label: state.autoUpdatePlugins ? '自动：开' : '自动：关',
            selected: state.autoUpdatePlugins,
            onTap: () => unawaited(ctrl.setAutoUpdatePlugins(!state.autoUpdatePlugins)),
          ),
        ],
      ),
    );
  }

  Widget _buildUiPluginsQuickLaunchStrip(
    BuildContext context,
    GrassBagAppState state,
    List<PluginItem> uiPlugins,
    GrassBagTokens t,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 4, bottom: 8),
          child: Row(
            children: [
              Icon(CupertinoIcons.macwindow, size: 14, color: t.primary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '有界面的插件 · 一键打开交互面板',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: t.text2),
                ),
              ),
              const SizedBox(width: 8),
              GestureDetector(
                onTap: () => Navigator.of(context).push(
                  GrassBagPageRoute<void>(
                    builder: (_) => OfficialWebPage(
                      hostName: state.activeHost.name,
                      customTitle: '网页版插件中心',
                      navKind: 'plugins',
                    ),
                  ),
                ),
                child: Text(
                  '网页版视图 →',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.primary),
                ),
              ),
            ],
          ),
        ),
        SizedBox(
          height: 82,
          child: ListView(
            scrollDirection: Axis.horizontal,
            clipBehavior: Clip.none,
            physics: const BouncingScrollPhysics(),
            children: [
              for (final p in uiPlugins)
                Padding(
                  padding: const EdgeInsets.only(right: 10),
                  child: GrassBagSpringTap(
                    onTap: () => launchPluginInteractiveUi(context, ref, p),
                    onLongPress: () => _openPluginDetail(context, p),
                    pressedScale: 0.96,
                    borderRadius: 16,
                    haptic: true,
                    child: SizedBox(
                        width: 158,
                        child: GrassBagCard(
                          borderRadius: 16,
                          padding: const EdgeInsets.all(10),
                          interactive: true,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Row(
                                children: [
                                  PluginIconAvatar(
                                    iconDataUrl: p.iconDataUrl,
                                    hasUi: true,
                                    official: p.official,
                                    enabled: p.enabled,
                                    size: 28,
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      p.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w700,
                                        color: t.text,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      p.sduiViewIds.isNotEmpty
                                          ? '原生面板 (SDUI)'
                                          : (p.clientPanelIds.isNotEmpty ? '独立 Web 面板' : '插件交互界面'),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(fontSize: 11, color: t.primary, fontWeight: FontWeight.w600),
                                    ),
                                  ),
                                  Icon(CupertinoIcons.arrow_up_right, size: 12, color: t.primary),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                ),
              if (state.sduiSurfaces.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(right: 10),
                  child: GrassBagSpringTap(
                    onTap: () => Navigator.of(context).push(
                      GrassBagPageRoute<void>(builder: (_) => const SduiExtensionsPage()),
                    ),
                    pressedScale: 0.96,
                    borderRadius: 16,
                    haptic: true,
                    child: SizedBox(
                      width: 148,
                      child: GrassBagCard(
                        borderRadius: 16,
                        padding: const EdgeInsets.all(10),
                        interactive: true,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Row(
                              children: [
                                GrassBagSquircleIcon(
                                  icon: CupertinoIcons.sparkles,
                                  color: t.dusk,
                                  size: 28,
                                  iconSize: 14,
                                  filled: true,
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    'SDUI 扩展',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: t.text),
                                  ),
                                ),
                              ],
                            ),
                            Text(
                              '${state.sduiSurfaces.length} 个原生界面',
                              style: TextStyle(fontSize: 11, color: t.dusk, fontWeight: FontWeight.w600),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildPluginListTile(
    BuildContext context,
    GrassBagAppState state,
    GrassBagController ctrl,
    GrassBagTokens t,
    PluginItem p,
  ) {
    final busy = _busyPluginIds.contains(p.id);
    final failedCount = p.rows.where((r) => r.fiberPhase == 'failed').length;
    final matchedNsCount = matchPluginNamespaces(p, state.effectiveDshNamespaces).length;

    return GrassBagListTile(
      leading: PluginIconAvatar(
        iconDataUrl: p.iconDataUrl,
        hasUi: p.hasInteractiveUi,
        official: p.official,
        enabled: p.enabled,
        hasError: p.hasError || failedCount > 0,
        size: 38,
      ),
      title: Row(
        children: [
          Flexible(
            child: Text(
              p.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontWeight: FontWeight.w600, color: t.text),
            ),
          ),
          if (p.hasInteractiveUi) ...[
            const SizedBox(width: 6),
            const GrassBagFeatureStatusPill(
              label: '界面',
              tone: GrassBagFeatureStatusTone.primary,
              compact: true,
            ),
          ],
          if (p.updateAvailable && p.latestVersion != null) ...[
            const SizedBox(width: 5),
            GrassBagFeatureStatusPill(
              label: '可更新 v${p.latestVersion}',
              tone: GrassBagFeatureStatusTone.success,
              compact: true,
            ),
          ],
          if (p.hasError || failedCount > 0) ...[
            const SizedBox(width: 5),
            const GrassBagFeatureStatusPill(
              label: '异常',
              tone: GrassBagFeatureStatusTone.danger,
              compact: true,
            ),
          ],
        ],
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            p.desc,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 12.5, color: t.text2),
          ),
          const SizedBox(height: 3),
          Wrap(
            spacing: 8,
            runSpacing: 2,
            children: [
              if (p.version.isNotEmpty)
                Text(
                  'v${p.version}',
                  style: TextStyle(fontFamily: 'monospace', fontSize: 11, color: t.text3),
                ),
              if (p.rows.isNotEmpty)
                Text(
                  '${p.rows.length} 组件',
                  style: TextStyle(fontSize: 11, color: t.text3),
                ),
              if (matchedNsCount > 0)
                Text(
                  '$matchedNsCount 项配置',
                  style: TextStyle(fontSize: 11, color: t.primary),
                ),
            ],
          ),
        ],
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (p.hasInteractiveUi && p.installed && p.enabled)
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: GrassBagSecondaryGlassButton(
                label: '打开',
                icon: CupertinoIcons.macwindow,
                height: 30,
                padding: const EdgeInsets.symmetric(horizontal: 9),
                tier: state.glassTier,
                insideGlass: true,
                accentForeground: true,
                onTap: () => launchPluginInteractiveUi(context, ref, p),
              ),
            ),
          if (p.isOnDemandAvailable)
            GrassBagSecondaryGlassButton(
              label: busy ? '安装中' : '安装',
              height: 30,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              tier: state.glassTier,
              insideGlass: true,
              accentForeground: true,
              onTap: busy
                  ? null
                  : () async {
                      setState(() => _busyPluginIds.add(p.id));
                      await ctrl.installPluginWithLogs(p.installSpec ?? p.id);
                      if (mounted) setState(() => _busyPluginIds.remove(p.id));
                    },
            )
          else if (p.isManagementRequired)
            const GrassBagFeatureStatusPill(
              label: '核心保护',
              tone: GrassBagFeatureStatusTone.warning,
              compact: true,
            )
          else
            GrassBagGlassSwitch(
              value: p.enabled,
              tier: state.glassTier,
              onChanged: busy
                  ? null
                  : (_) async {
                      setState(() => _busyPluginIds.add(p.id));
                      await ctrl.togglePlugin(p.id);
                      if (mounted) setState(() => _busyPluginIds.remove(p.id));
                    },
            ),
        ],
      ),
      onTap: () => _openPluginDetail(context, p),
    );
  }

  // ---------------- TAB 1: MARKET (DESKTOP DSH PARITY) ----------------

  List<Widget> _buildMarketSlivers(
    BuildContext context,
    GrassBagAppState state,
    GrassBagController ctrl,
    GrassBagTokens t,
  ) {
    final activeIdx = state.marketIndexes
        .where((i) => i.url == state.activeMarketIndexUrl)
        .firstOrNull;

    return [
      SliverToBoxAdapter(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Market Index Selector & Manager bar
            GrassBagCard(
              borderRadius: 16,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Row(
                children: [
                  Icon(CupertinoIcons.globe, size: 15, color: t.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          activeIdx?.displayTitle ??
                              (state.marketIndexes.isNotEmpty
                                  ? state.marketIndexes.first.displayTitle
                                  : '默认市场索引 / npm 镜像'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: t.text),
                        ),
                        if (state.marketTotal > 0)
                          Text(
                            '共收录 ${state.marketTotal} 个插件',
                            style: TextStyle(fontSize: 11.5, color: t.text3),
                          ),
                      ],
                    ),
                  ),
                  if (state.marketIndexes.length > 1)
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: GrassBagSecondaryGlassButton(
                        label: '切换源',
                        height: 28,
                        padding: const EdgeInsets.symmetric(horizontal: 9),
                        tier: state.glassTier,
                        insideGlass: true,
                        onTap: () => _showSwitchIndexPicker(context, state),
                      ),
                    ),
                  GrassBagSecondaryGlassButton(
                    label: '管理源',
                    height: 28,
                    padding: const EdgeInsets.symmetric(horizontal: 9),
                    tier: state.glassTier,
                    insideGlass: true,
                    accentForeground: true,
                    onTap: () => _openMarketIndexesSheet(context),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),

            // Search bar + sort toggle
            Row(
              children: [
                Expanded(
                  child: GrassBagGlassSearchBar(
                    controller: _marketSearchCtrl,
                    tier: state.glassTier,
                    placeholder: '搜索插件市场（关键词、作者或包名）…',
                    onSubmitted: (v) => unawaited(_runMarketSearch(v)),
                    onChanged: (v) {
                      setState(() => _marketQuery = v);
                      _searchTimer?.cancel();
                      if (v.isEmpty) {
                        unawaited(_runMarketSearch(''));
                        return;
                      }
                      _searchTimer = Timer(const Duration(milliseconds: 380), () {
                        if (mounted) unawaited(_runMarketSearch(v));
                      });
                    },
                  ),
                ),
                const SizedBox(width: 8),
                GrassBagSecondaryGlassButton(
                  label: _marketSort == 'index' ? '默认序' : '相关度',
                  icon: CupertinoIcons.sort_down,
                  height: 40,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  tier: state.glassTier,
                  onTap: () {
                    final next = _marketSort == 'index' ? 'relevance' : 'index';
                    unawaited(_runMarketSearch(_marketQuery, sortKind: next));
                  },
                ),
              ],
            ),
            const SizedBox(height: 10),

            // Category chips (populated from real DSH Market metadata)
            if (state.marketCategories.isNotEmpty) ...[
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                clipBehavior: Clip.none,
                physics: const BouncingScrollPhysics(),
                child: Row(
                  children: [
                    _FilterPill(
                      label: '全部分类',
                      selected: _marketCategory == null,
                      onTap: () => unawaited(_runMarketSearch(_marketQuery, clearCategory: true)),
                    ),
                    const SizedBox(width: 7),
                    for (final cat in state.marketCategories) ...[
                      _FilterPill(
                        label: cat,
                        selected: _marketCategory == cat,
                        onTap: () => unawaited(_runMarketSearch(_marketQuery, category: cat)),
                      ),
                      const SizedBox(width: 7),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 12),
            ],

            // Live install progress card (real-time WS install-log + Cancel + pendingBuilds retry)
            if (state.activeInstallRequestId != null) ...[
              _buildLiveInstallCard(state, ctrl, t),
              const SizedBox(height: 12),
            ],

            if (state.marketError != null) ...[
              GrassBagStatusBanner(
                tone: GrassBagBannerTone.error,
                icon: CupertinoIcons.exclamationmark_triangle_fill,
                title: '市场查询失败',
                message: state.marketError!,
                borderRadius: 16,
                padding: const EdgeInsets.all(12),
                trailing: GrassBagSecondaryGlassButton(
                  label: '重试',
                  height: 30,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  tier: state.glassTier,
                  insideGlass: true,
                  accentForeground: true,
                  onTap: () => unawaited(_runMarketSearch(_marketQuery)),
                ),
              ),
              const SizedBox(height: 12),
            ],
          ],
        ),
      ),
      if (state.searchingMarket && state.marketPlugins.isEmpty)
        const SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.only(top: 28),
            child: GrassBagFeatureSkeletonList(
              preset: GrassBagFeatureSkeletonPreset.plugin,
            ),
          ),
        )
      else if (state.marketPlugins.isEmpty)
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.only(top: 20),
            child: GrassBagFeatureEmptyCard(
              icon: CupertinoIcons.bag,
              title: '暂无匹配插件',
              subtitle: '可尝试更换搜索词、切换市场索引源，或点击右上角「+」通过包名 / Git 地址直接安装。',
              tier: state.glassTier,
            ),
          ),
        )
      else ...[
        SliverList.separated(
          itemCount: state.marketPlugins.length,
          separatorBuilder: (_, __) => const SizedBox(height: 10),
          itemBuilder: (ctx, i) {
            final item = state.marketPlugins[i];
            return _buildMarketCard(ctx, state, ctrl, t, item);
          },
        ),
        if (state.marketNextOffset != null)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.only(top: 14),
              child: GrassBagSecondaryGlassButton(
                label: state.searchingMarket ? '正在加载更多…' : '加载更多插件',
                height: 40,
                tier: state.glassTier,
                accentForeground: true,
                onTap: state.searchingMarket
                    ? null
                    : () => unawaited(
                          _runMarketSearch(
                            _marketQuery,
                            offset: state.marketNextOffset!,
                            append: true,
                          ),
                        ),
              ),
            ),
          ),
      ],
    ];
  }

  Widget _buildMarketCard(
    BuildContext context,
    GrassBagAppState state,
    GrassBagController ctrl,
    GrassBagTokens t,
    PluginMarketEntry item,
  ) {
    final isInstalled = item.installed;
    final canUpdate = item.hasUpdate;

    return GrassBagSpringTap(
      onTap: () => _openMarketDetailSheet(context, item),
      pressedScale: 0.985,
      borderRadius: 18,
      haptic: true,
      child: GrassBagCard(
        borderRadius: 18,
        padding: const EdgeInsets.all(14),
        interactive: true,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                PluginIconAvatar(
                  iconDataUrl: item.iconDataUrl,
                  hasUi: item.labels.any((l) => l.toLowerCase().contains('ui')),
                  official: state.kernel.bundles.isOfficialBundle(item.name),
                  enabled: true,
                  size: 40,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        item.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: t.text),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '${item.name} · v${item.version}${item.author.isNotEmpty ? ' · ${item.author}' : ''}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11.5, color: t.text3),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                if (item.installing)
                  SizedBox(
                    width: 24,
                    height: 24,
                    child: Center(child: GrassBagActivityIndicator(radius: 8, color: t.primary)),
                  )
                else if (canUpdate)
                  GrassBagPrimaryGlassButton(
                    label: '更新',
                    height: 32,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    tier: state.glassTier,
                    onTap: () => unawaited(ctrl.updatePluginBundle(item.name, version: item.version)),
                  )
                else if (isInstalled)
                  GrassBagFeatureStatusPill(
                    label: item.installedVersion != null ? '已装 v${item.installedVersion}' : '已安装',
                    tone: GrassBagFeatureStatusTone.success,
                    compact: true,
                  )
                else
                  GrassBagPrimaryGlassButton(
                    label: '安装',
                    height: 32,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    tier: state.glassTier,
                    onTap: () => unawaited(ctrl.installMarketPlugin(item.name)),
                  ),
              ],
            ),
            if (item.desc.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                item.desc,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 13, color: t.text2, height: 1.4),
              ),
            ],
            if (item.category != null || item.labels.isNotEmpty) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  if (item.category != null)
                    GrassBagFeatureStatusPill(
                      label: item.category!,
                      tone: GrassBagFeatureStatusTone.primary,
                      compact: true,
                    ),
                  for (final lbl in item.labels.take(4))
                    GrassBagFeatureStatusPill(
                      label: lbl,
                      tone: GrassBagFeatureStatusTone.neutral,
                      compact: true,
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  void _showSwitchIndexPicker(BuildContext context, GrassBagAppState state) {
    showGrassBagSheet<void>(
      context,
      title: '选择插件市场索引源',
      subtitle: '切换远程插件索引目录',
      icon: CupertinoIcons.globe,
      preferredHeight: 360,
      bodyBuilder: (sheetCtx) {
        final t = GrassBagTokens.of(sheetCtx);
        return GrassBagSheetSection(
          children: [
            for (var i = 0; i < state.marketIndexes.length; i++)
              GrassBagListTile(
                selected: state.marketIndexes[i].url == state.activeMarketIndexUrl,
                title: Text(
                  state.marketIndexes[i].displayTitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: state.marketIndexes[i].url == state.activeMarketIndexUrl
                        ? FontWeight.w700
                        : FontWeight.w500,
                    color: state.marketIndexes[i].url == state.activeMarketIndexUrl
                        ? t.primary
                        : t.text,
                  ),
                ),
                subtitle: Text(
                  state.marketIndexes[i].url,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11.5, color: t.text3),
                ),
                trailing: state.marketIndexes[i].url == state.activeMarketIndexUrl
                    ? Icon(CupertinoIcons.checkmark_alt, size: 16, color: t.primary)
                    : null,
                onTap: () {
                  final idx = state.marketIndexes[i];
                  Navigator.of(sheetCtx).pop();
                  unawaited(_runMarketSearch(_marketQuery, indexUrl: idx.url, clearCategory: true));
                },
              ),
          ],
        );
      },
    );
  }

  Widget _buildLiveInstallCard(
    GrassBagAppState state,
    GrassBagController ctrl,
    GrassBagTokens t,
  ) {
    final running = state.activeInstallState == 'running';
    final needsBuild = state.activeInstallState == 'needs-build-approval';
    final failed = state.activeInstallState == 'failed';

    return GrassBagCard(
      borderRadius: 18,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              if (running)
                SizedBox(
                  width: 18,
                  height: 18,
                  child: Center(child: GrassBagActivityIndicator(radius: 7.5, color: t.primary)),
                )
              else
                Icon(
                  failed || needsBuild
                      ? CupertinoIcons.exclamationmark_triangle_fill
                      : CupertinoIcons.checkmark_circle_fill,
                  size: 17,
                  color: failed ? t.err : (needsBuild ? t.warn : t.ok),
                ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  running
                      ? '正在安装 ${state.activeInstallSpec ?? ''}…'
                      : (needsBuild
                          ? '需要批准构建脚本：${state.pendingBuildPackages.join(', ')}'
                          : '安装任务：${state.activeInstallSpec ?? ''}'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: t.text),
                ),
              ),
              if (running)
                GrassBagSecondaryGlassButton(
                  label: '取消',
                  height: 28,
                  padding: const EdgeInsets.symmetric(horizontal: 9),
                  tier: state.glassTier,
                  insideGlass: true,
                  onTap: () => unawaited(ctrl.cancelActivePluginInstall()),
                )
              else
                Semantics(
                  button: true,
                  label: '收起安装日志',
                  child: GrassBagSpringTap(
                    haptic: true,
                    enablePointerGlow: false,
                    onTap: ctrl.clearActivePluginInstall,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                      child: Text('收起', style: TextStyle(fontSize: 12.5, color: t.text3)),
                    ),
                  ),
                ),
            ],
          ),
          if (state.activeInstallLogs.isNotEmpty) ...[
            const SizedBox(height: 8),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 130),
              child: GrassBagFresnelGlassSurface(
                width: double.infinity,
                borderRadius: 12,
                innerWell: true,
                tintColor: t.codeBg,
                padding: const EdgeInsets.all(10),
                child: SingleChildScrollView(
                  reverse: true,
                  child: SelectableText(
                    state.activeInstallLogs.join('\n'),
                    contextMenuBuilder: buildGrassBagEditableContextMenu,
                    style: TextStyle(fontFamily: 'monospace', fontSize: 11, color: t.text2, height: 1.4),
                  ),
                ),
              ),
            ),
          ],
          if (needsBuild && state.activeInstallSpec != null) ...[
            const SizedBox(height: 10),
            GrassBagPrimaryGlassButton(
              label: '批准构建脚本并重试安装',
              icon: CupertinoIcons.checkmark_shield_fill,
              height: 36,
              tier: state.glassTier,
              onTap: () => unawaited(
                ctrl.installPluginWithLogs(
                  state.activeInstallSpec!,
                  approvedBuilds: state.pendingBuildPackages,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  // ---------------- TAB 2: DYNAMIC CORDIS ----------------

  List<Widget> _buildDynamicCordisSlivers(
    BuildContext context,
    GrassBagAppState state,
    GrassBagController ctrl,
    GrassBagTokens t,
  ) {
    if (state.dynamicCordis.isEmpty && _initialLoading) {
      return const [
        SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.only(top: 72),
            child: GrassBagFeatureSkeletonList(
              preset: GrassBagFeatureSkeletonPreset.plugin,
            ),
          ),
        ),
      ];
    }
    if (state.dynamicCordis.isEmpty) {
      return [
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.only(top: 56),
            child: GrassBagFeatureEmptyCard(
              icon: CupertinoIcons.bolt_circle,
              title: '暂无动态模块',
              subtitle: '由智能体按需动态定义并加载的运行时扩展会实时展示在此，支持启停与移除。',
              tier: state.glassTier,
            ),
          ),
        ),
      ];
    }

    return [
      SliverList.separated(
        itemCount: state.dynamicCordis.length,
        separatorBuilder: (_, __) => const SizedBox(height: 10),
        itemBuilder: (ctx, i) {
          final item = state.dynamicCordis[i];
          final running = item.status.toLowerCase() == 'running' || item.status.toLowerCase() == 'active';
          return GrassBagCard(
            borderRadius: 18,
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    GrassBagSquircleIcon(
                      icon: CupertinoIcons.bolt_fill,
                      color: running ? t.ok : t.text3,
                      size: 36,
                      iconSize: 16,
                      filled: running,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            item.name,
                            style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: t.text),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            'ID: ${item.id}',
                            style: TextStyle(fontSize: 12, color: t.text3),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    GrassBagFeatureStatusPill(
                      label: running ? '运行中' : item.status,
                      tone: running
                          ? GrassBagFeatureStatusTone.success
                          : GrassBagFeatureStatusTone.neutral,
                      showDot: running,
                      pulsing: running,
                      compact: true,
                    ),
                  ],
                ),
                if (item.description.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text(item.description, style: TextStyle(fontSize: 13, color: t.text2, height: 1.4)),
                ],
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: GrassBagSecondaryGlassButton(
                        label: running ? '停止模块' : '启动模块',
                        icon: running ? CupertinoIcons.stop_circle : CupertinoIcons.play_circle,
                        height: 36,
                        tier: state.glassTier,
                        insideGlass: true,
                        accentForeground: !running,
                        onTap: () => unawaited(ctrl.cordisAction(item.id, running ? 'stop' : 'run')),
                      ),
                    ),
                    const SizedBox(width: 10),
                    GrassBagSecondaryGlassButton(
                      label: '移除',
                      icon: CupertinoIcons.trash,
                      height: 36,
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      tier: state.glassTier,
                      insideGlass: true,
                      destructive: true,
                      onTap: () async {
                        final ok = await showGrassBagConfirmDialog(
                          ctx,
                          title: '移除动态模块',
                          message: '确定取消定义并移除动态模块「${item.name}」？',
                          confirmLabel: '移除',
                          isDestructive: true,
                        );
                        if (ok) {
                          unawaited(ctrl.cordisAction(item.id, 'undefine'));
                        }
                      },
                    ),
                  ],
                ),
              ],
            ),
          );
        },
      ),
    ];
  }
}

// ---------------- SUPPORTING SHEETS & WIDGETS ----------------

class _FilterPill extends StatelessWidget {
  const _FilterPill({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GrassBagFilterChip(
      label: label,
      selected: selected,
      onTap: onTap,
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
      fontSize: 12.5,
    );
  }
}

class _CustomInstallPluginBody extends ConsumerStatefulWidget {
  const _CustomInstallPluginBody();

  @override
  ConsumerState<_CustomInstallPluginBody> createState() => _CustomInstallPluginBodyState();
}

class _CustomInstallPluginBodyState extends ConsumerState<_CustomInstallPluginBody> {
  final TextEditingController _specCtrl = TextEditingController();
  List<Map<String, dynamic>> _registries = const [];
  String? _selectedRegistry;
  Map<String, dynamic>? _inspection;
  bool _inspecting = false;
  bool _installing = false;

  @override
  void initState() {
    super.initState();
    unawaited(_loadRegistries());
  }

  Future<void> _loadRegistries() async {
    final regs = await ref.read(appProvider.notifier).fetchPluginRegistries();
    if (!mounted) return;
    setState(() => _registries = regs);
  }

  @override
  void dispose() {
    _specCtrl.dispose();
    super.dispose();
  }

  Future<void> _inspect() async {
    final spec = _specCtrl.text.trim();
    if (spec.isEmpty) return;
    setState(() {
      _inspecting = true;
      _inspection = null;
    });
    final res = await ref.read(appProvider.notifier).inspectPluginSpec(spec, registry: _selectedRegistry);
    if (!mounted) return;
    setState(() {
      _inspection = res;
      _inspecting = false;
    });
  }

  Future<void> _install() async {
    final spec = _specCtrl.text.trim();
    if (spec.isEmpty) {
      ref.read(appProvider.notifier).showToast('请输入插件包名、Git 地址或本地路径', tone: ToastTone.warn);
      return;
    }
    final ctrl = ref.read(appProvider.notifier);
    if (!ref.read(appProvider).isDshConnected) {
      ctrl.showToast('当前未连接主机，无法安装插件', tone: ToastTone.warn);
      return;
    }
    setState(() => _installing = true);
    final selectedReg = _selectedRegistry;
    Navigator.of(context).pop();
    unawaited(
      ctrl.installPluginWithLogs(
        spec,
        registry: selectedReg,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final tier = ref.watch(appProvider.select((s) => s.glassTier));

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GrassBagTextField(
          controller: _specCtrl,
          autofocus: true,
          insideGlass: true,
          monospace: true,
          fontSize: 13.5,
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
          placeholder: '例如：dshmarket 或 https://github.com/... 或 /path/to/plugin',
          onSubmitted: (_) {
            if (!_installing) unawaited(_install());
          },
        ),
        if (_registries.isNotEmpty) ...[
          const SizedBox(height: 12),
          Text('下载镜像源（可选）', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.text2)),
          const SizedBox(height: 6),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            clipBehavior: Clip.none,
            physics: const BouncingScrollPhysics(),
            child: Row(
              children: [
                _FilterPill(
                  label: '自动默认',
                  selected: _selectedRegistry == null,
                  onTap: () => setState(() => _selectedRegistry = null),
                ),
                const SizedBox(width: 6),
                for (final r in _registries) ...[
                  if ((r['url']?.toString() ?? '').isNotEmpty) ...[
                    _FilterPill(
                      label: (r['name'] ?? r['label'] ?? r['url']).toString(),
                      selected: _selectedRegistry == r['url'].toString(),
                      onTap: () => setState(() => _selectedRegistry = r['url'].toString()),
                    ),
                    const SizedBox(width: 6),
                  ],
                ],
              ],
            ),
          ),
        ],
        const SizedBox(height: 12),
        Row(
          children: [
            GrassBagSecondaryGlassButton(
              label: _inspecting ? '预检中…' : '预检清单',
              icon: CupertinoIcons.search,
              height: 40,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              tier: tier,
              insideGlass: true,
              onTap: _inspecting || _installing ? null : _inspect,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: GrassBagPrimaryGlassButton(
                label: _installing ? '正在安装…' : '立即安装插件',
                icon: CupertinoIcons.cloud_download_fill,
                height: 40,
                tier: tier,
                insideGlass: true,
                onTap: _installing ? null : _install,
              ),
            ),
          ],
        ),
        if (_inspection != null) ...[
          const SizedBox(height: 14),
          GrassBagFresnelGlassSurface(
            borderRadius: 14,
            innerWell: true,
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '预检结果：${_inspection!['name'] ?? _specCtrl.text.trim()}',
                  style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: t.text),
                ),
                const SizedBox(height: 4),
                Text(
                  '版本：${_inspection!['version'] ?? '未知'} · ${_inspection!['description'] ?? '无简介'}',
                  style: TextStyle(fontSize: 12.5, color: t.text2),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}

class _MarketPluginDetailSheetBody extends ConsumerStatefulWidget {
  const _MarketPluginDetailSheetBody({required this.entry});

  final PluginMarketEntry entry;

  @override
  ConsumerState<_MarketPluginDetailSheetBody> createState() => _MarketPluginDetailSheetBodyState();
}

class _MarketPluginDetailSheetBodyState extends ConsumerState<_MarketPluginDetailSheetBody> {
  PluginBundleDetail? _detail;
  bool _loading = true;
  late String _selectedVersion;
  bool _installing = false;

  @override
  void initState() {
    super.initState();
    _selectedVersion = widget.entry.version;
    unawaited(_load());
  }

  Future<void> _load({bool refresh = false}) async {
    setState(() => _loading = true);
    final res = await ref.read(appProvider.notifier).fetchPluginMarketDetail(
          name: widget.entry.name,
          url: widget.entry.indexUrl,
          version: _selectedVersion != 'latest' ? _selectedVersion : null,
          refresh: refresh,
        );
    if (!mounted) return;
    setState(() {
      _detail = res.detail;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final tier = ref.watch(appProvider.select((s) => s.glassTier));
    final kernel = ref.watch(appProvider.select((s) => s.kernel));
    final ctrl = ref.read(appProvider.notifier);
    final e = widget.entry;
    final specToInstall = (_selectedVersion.isNotEmpty && _selectedVersion != 'latest')
        ? '${e.name}@$_selectedVersion'
        : e.name;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            PluginIconAvatar(
              iconDataUrl: e.iconDataUrl,
              hasUi: e.labels.any((l) => l.toLowerCase().contains('ui')),
              official: kernel.bundles.isOfficialBundle(e.name),
              enabled: true,
              size: 48,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(e.displayName, style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: t.text)),
                  const SizedBox(height: 2),
                  Text(
                    '作者：${e.author} · ${e.name}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: t.text3),
                  ),
                ],
              ),
            ),
          ],
        ),
        if (e.desc.isNotEmpty) ...[
          const SizedBox(height: 10),
          Text(e.desc, style: TextStyle(fontSize: 13.5, color: t.text2, height: 1.45)),
        ],
        if (e.versions.length > 1) ...[
          const SizedBox(height: 12),
          Text('选择安装版本', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.text2)),
          const SizedBox(height: 6),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            clipBehavior: Clip.none,
            physics: const BouncingScrollPhysics(),
            child: Row(
              children: [
                for (final v in e.versions.take(10)) ...[
                  _FilterPill(
                    label: 'v$v',
                    selected: _selectedVersion == v,
                    onTap: () {
                      setState(() => _selectedVersion = v);
                      unawaited(_load());
                    },
                  ),
                  const SizedBox(width: 6),
                ],
              ],
            ),
          ),
        ],
        const SizedBox(height: 14),
        Row(
          children: [
            Expanded(
              child: GrassBagPrimaryGlassButton(
                label: _installing
                    ? '正在安装…'
                    : (e.hasUpdate
                        ? '更新到 v$_selectedVersion'
                        : (e.installed ? '重新安装 v$_selectedVersion' : '安装 v$_selectedVersion')),
                icon: CupertinoIcons.cloud_download_fill,
                height: 42,
                tier: tier,
                insideGlass: true,
                onTap: _installing
                    ? null
                    : () {
                        if (!ref.read(appProvider).isDshConnected) {
                          ctrl.showToast('当前未连接主机，无法安装插件', tone: ToastTone.warn);
                          return;
                        }
                        setState(() => _installing = true);
                        Navigator.of(context).pop();
                        unawaited(ctrl.installPluginWithLogs(specToInstall));
                      },
              ),
            ),
            if (e.homepage != null && e.homepage!.isNotEmpty) ...[
              const SizedBox(width: 8),
              GrassBagSecondaryGlassButton(
                label: '复制主页',
                height: 42,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                tier: tier,
                insideGlass: true,
                onTap: () {
                  Clipboard.setData(ClipboardData(text: e.homepage!));
                  ctrl.showToast('已复制插件主页链接');
                },
              ),
            ],
          ],
        ),
        const SizedBox(height: 16),
        Divider(height: 0.6, color: t.sep),
        const SizedBox(height: 12),
        if (_loading)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 28),
            child: Center(child: GrassBagActivityIndicator(radius: 10, color: t.primary)),
          )
        else if (_detail != null && _detail!.hasMarkdown)
          PluginReadmeMarkdownView(markdown: _detail!.markdown)
        else
          Text('该插件在市场索引中未提供详情说明文档。', style: TextStyle(fontSize: 13, color: t.text3)),
      ],
    );
  }
}

class _MarketIndexesSheetBody extends ConsumerStatefulWidget {
  const _MarketIndexesSheetBody({required this.onSaved});

  final VoidCallback onSaved;

  @override
  ConsumerState<_MarketIndexesSheetBody> createState() => _MarketIndexesSheetBodyState();
}

class _MarketIndexesSheetBodyState extends ConsumerState<_MarketIndexesSheetBody> {
  final TextEditingController _urlCtrl = TextEditingController();
  late List<String> _urls;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _urls = ref.read(appProvider).marketIndexes.map((i) => i.url).toList();
  }

  @override
  void dispose() {
    _urlCtrl.dispose();
    super.dispose();
  }

  void _addUrl() {
    final u = _urlCtrl.text.trim();
    if (u.isEmpty) return;
    if (!u.startsWith('http://') && !u.startsWith('https://')) {
      ref.read(appProvider.notifier).showToast('索引地址需以 http:// 或 https:// 开头', tone: ToastTone.warn);
      return;
    }
    if (!_urls.contains(u)) {
      setState(() {
        _urls = [..._urls, u];
        _urlCtrl.clear();
      });
    }
  }

  Future<void> _save() async {
    setState(() => _saving = true);
    final ok = await ref.read(appProvider.notifier).setPluginMarketIndexes(_urls);
    if (!mounted) return;
    setState(() => _saving = false);
    if (ok) {
      widget.onSaved();
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final tier = ref.watch(appProvider.select((s) => s.glassTier));

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: GrassBagTextField(
                controller: _urlCtrl,
                insideGlass: true,
                fontSize: 13,
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                placeholder: 'https://.../index.json',
                onSubmitted: (_) => _addUrl(),
              ),
            ),
            const SizedBox(width: 8),
            GrassBagSecondaryGlassButton(
              label: '添加',
              height: 38,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              tier: tier,
              insideGlass: true,
              accentForeground: true,
              onTap: _addUrl,
            ),
          ],
        ),
        const SizedBox(height: 12),
        if (_urls.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 18),
            child: Text('当前未配置索引源，将自动使用 npm 镜像源。', style: TextStyle(fontSize: 13, color: t.text3)),
          )
        else
          for (int i = 0; i < _urls.length; i++)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: GrassBagFresnelGlassSurface(
                borderRadius: 12,
                innerWell: true,
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        _urls[i],
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontFamily: 'monospace', fontSize: 12, color: t.text),
                      ),
                    ),
                    Semantics(
                      button: true,
                      label: '移除索引源',
                      child: GrassBagSpringTap(
                        haptic: true,
                        enablePointerGlow: false,
                        onTap: () => setState(() => _urls.removeAt(i)),
                        child: Padding(
                          padding: const EdgeInsets.all(6),
                          child: Icon(CupertinoIcons.minus_circle_fill, size: 19, color: t.err),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
        const SizedBox(height: 14),
        GrassBagPrimaryGlassButton(
          label: _saving ? '正在保存…' : '保存索引源配置',
          height: 42,
          tier: tier,
          insideGlass: true,
          onTap: _saving ? null : _save,
        ),
      ],
    );
  }
}

class _PluginInventorySheetBody extends ConsumerStatefulWidget {
  const _PluginInventorySheetBody();

  @override
  ConsumerState<_PluginInventorySheetBody> createState() => _PluginInventorySheetBodyState();
}

class _PluginInventorySheetBodyState extends ConsumerState<_PluginInventorySheetBody> {
  List<Map<String, dynamic>> _items = const [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final list = await ref.read(appProvider.notifier).fetchPluginInventory();
    if (!mounted) return;
    setState(() {
      _items = list;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    if (_loading) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 36),
        child: Center(child: GrassBagActivityIndicator(radius: 10, color: t.primary)),
      );
    }
    if (_items.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 28),
        child: Center(
          child: Text('未获取到运行时模块清单', style: TextStyle(fontSize: 13.5, color: t.text3)),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '共 ${_items.length} 个运行时模块',
          style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: t.text2),
        ),
        const SizedBox(height: 8),
        for (final item in _items)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: GrassBagFresnelGlassSurface(
              borderRadius: 12,
              innerWell: true,
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8.5),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          (item['name'] ?? item['moduleName'] ?? item['id'] ?? '').toString(),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontFamily: 'monospace', fontSize: 12, fontWeight: FontWeight.w600, color: t.text),
                        ),
                        if ((item['version'] ?? item['source'] ?? '').toString().isNotEmpty)
                          Text(
                            '${item['version'] != null ? 'v${item['version']}' : ''}${item['source'] != null ? ' · ${item['source']}' : ''}',
                            style: TextStyle(fontSize: 11, color: t.text3),
                          ),
                      ],
                    ),
                  ),
                  if (item['enabled'] != null)
                    GrassBagFeatureStatusPill(
                      label: item['enabled'] == true ? '启用' : '停用',
                      tone: item['enabled'] == true
                          ? GrassBagFeatureStatusTone.success
                          : GrassBagFeatureStatusTone.neutral,
                      compact: true,
                    ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}
