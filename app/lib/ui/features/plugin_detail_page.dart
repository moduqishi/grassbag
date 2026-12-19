import 'dart:async';
import 'dart:convert';

import 'package:flutter/cupertino.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/native_bridge.dart';
import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/ui_adapter.dart';
import '../common/grassbag_sheets.dart';
import '../common/preview_webview_pane.dart';
import '../settings/dsh_settings_sheets.dart';
import '../web/official_web_page.dart';
import '../web/web_embed.dart';
import 'sdui_extensions_page.dart';

final Map<String, Uint8List?> _decodedPluginIconCache = <String, Uint8List?>{};

Uint8List? _decodeRasterDataUrl(String? raw) {
  if (raw == null || raw.isEmpty) return null;
  if (_decodedPluginIconCache.containsKey(raw)) return _decodedPluginIconCache[raw];
  Uint8List? result;
  if (raw.startsWith('data:image/') && !raw.startsWith('data:image/svg')) {
    final comma = raw.indexOf(',');
    if (comma > 0 && raw.substring(0, comma).contains(';base64')) {
      try {
        final decoded = base64Decode(raw.substring(comma + 1).trim());
        if (decoded.isNotEmpty) result = decoded;
      } catch (_) {
        result = null;
      }
    }
  }
  if (_decodedPluginIconCache.length > 120) _decodedPluginIconCache.clear();
  _decodedPluginIconCache[raw] = result;
  return result;
}

/// Renders a plugin's real `meta.icon` (base64 raster data URL) or crisp fallback squircle icon.
class PluginIconAvatar extends StatelessWidget {
  const PluginIconAvatar({
    super.key,
    required this.iconDataUrl,
    required this.hasUi,
    required this.official,
    required this.enabled,
    this.hasError = false,
    this.size = 40,
  });

  final String? iconDataUrl;
  final bool hasUi;
  final bool official;
  final bool enabled;
  final bool hasError;
  final double size;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final highContrast = MediaQuery.highContrastOf(context);
    final iconBorderSide = highContrast
        ? BorderSide(color: t.sepStrong, width: 1.0)
        : ambientTier == GrassBagGlassTier.solid
            ? BorderSide(color: t.sep, width: 0.5)
            : BorderSide(
                color: t.isDark
                    ? Colors.white.withValues(alpha: 0.08)
                    : const Color(0x0D0E1E32),
                width: 0.5,
              );
    final bytes = _decodeRasterDataUrl(iconDataUrl);
    if (bytes != null) {
      return DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: ShapeDecoration(
          shape: RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(size * 0.28),
            side: iconBorderSide,
          ),
        ),
        child: ClipRSuperellipse(
          borderRadius: BorderRadius.circular(size * 0.28),
          child: ColoredBox(
            color: t.fill2,
            child: SizedBox(
              width: size,
              height: size,
              child: Image.memory(
                bytes,
                width: size,
                height: size,
                fit: BoxFit.cover,
                gaplessPlayback: true,
                errorBuilder: (_, __, ___) => _fallback(t),
              ),
            ),
          ),
        ),
      );
    }
    return _fallback(t);
  }

  Widget _fallback(GrassBagTokens t) {
    final color = hasError
        ? t.err
        : hasUi
            ? t.primary
            : (official ? (t.isDark ? const Color(0xFF7FA3F2) : const Color(0xFF425EA8)) : t.ok);
    final icon = hasError
        ? CupertinoIcons.exclamationmark_triangle_fill
        : hasUi
            ? CupertinoIcons.macwindow
            : (official ? CupertinoIcons.cube_box_fill : CupertinoIcons.square_stack_3d_up_fill);
    return GrassBagSquircleIcon(
      icon: icon,
      color: enabled ? color : t.text3,
      size: size,
      iconSize: size * 0.46,
      filled: enabled && (hasUi || !official),
    );
  }
}

/// Matches ALL structured settings namespaces belonging to a given plugin bundle
/// (via `rows[].rowId`, `rows[].moduleName`, and `plugin.id`).
List<DshSettingsNamespace> matchPluginNamespaces(
  PluginItem plugin,
  List<DshSettingsNamespace> allNamespaces, {
  AgentKernelPort? kernel,
}) {
  if (allNamespaces.isEmpty) return const [];
  final activeDescriptor = (kernel ?? kDefaultAgentKernel).descriptor;
  final tokens = <String>{};
  final collapsedTokens = <String>{};
  void addToken(String raw) {
    final clean = raw.trim().toLowerCase();
    if (clean.isEmpty) return;
    tokens.add(clean);
    final strippedScope = clean.replaceFirst(RegExp(r'^@[^/]+/'), '');
    tokens.add(strippedScope);
    final strippedKernel = activeDescriptor.stripKernelPackagePrefix(strippedScope);
    if (strippedKernel.isNotEmpty) {
      tokens.add(strippedKernel);
      final strippedSuffix = strippedKernel.replaceFirst(RegExp(r'-plugin$'), '');
      if (strippedSuffix.isNotEmpty) tokens.add(strippedSuffix);
    }
    final slashBase = strippedKernel.split('/').first;
    if (slashBase.isNotEmpty) tokens.add(slashBase);
    for (final t in [strippedScope, strippedKernel, slashBase]) {
      final collapsed = t.replaceAll(RegExp(r'[-_./]+'), '');
      if (collapsed.length >= 5) collapsedTokens.add(collapsed);
    }
  }

  addToken(plugin.id);
  for (final row in plugin.rows) {
    addToken(row.rowId);
    addToken(row.moduleName);
  }

  final matched = <DshSettingsNamespace>[];
  for (final ns in allNamespaces) {
    final n = ns.ns.toLowerCase();
    if (tokens.contains(n)) {
      matched.add(ns);
      continue;
    }
    final collapsedNs = n.replaceFirst(RegExp(r'^llm-'), '').replaceAll(RegExp(r'[-_./]+'), '');
    if (collapsedNs.length >= 5 && collapsedTokens.contains(collapsedNs)) {
      matched.add(ns);
      continue;
    }
    final hit = tokens.any(
      (tok) =>
          tok.length >= 4 &&
          (n == tok ||
              n == 'llm-$tok' ||
              n.startsWith('$tok-') ||
              tok.endsWith('-$n')),
    );
    if (hit) matched.add(ns);
  }
  return matched;
}

/// Launches the interactive UI of a UI-bearing plugin via SDUI or deep-linked OfficialWebPage.
void launchPluginInteractiveUi(
  BuildContext context,
  WidgetRef ref,
  PluginItem plugin, {
  String? preferredNavKind,
  String? preferredNavTarget,
}) {
  final state = ref.read(appProvider);
  final ctrl = ref.read(appProvider.notifier);
  final kernel = state.kernel;

  if (kernel.capabilities.sduiExtensions &&
      (preferredNavKind == 'sdui' ||
          (preferredNavKind == null && plugin.sduiViewIds.isNotEmpty && !plugin.hasClientUi))) {
    final targetView = preferredNavTarget ??
        (plugin.sduiViewIds.isNotEmpty ? plugin.sduiViewIds.first : null);
    Navigator.of(context).push(
      GrassBagPageRoute<void>(
        builder: (_) => SduiExtensionsPage(initialViewId: targetView),
      ),
    );
    return;
  }

  if (!plugin.enabled) {
    ctrl.showToast('请先启用「${plugin.name}」后再打开其交互界面', tone: ToastTone.warn);
    return;
  }

  if (!state.activeHost.isLocal && state.liveCapabilities?.hasDomain('webTicket') == false) {
    ctrl.showToast(
      '当前通过桌面端局域网桥接连接，请在电脑端 ${kernel.descriptor.effectiveShortName} Desktop 侧栏直接打开「${plugin.name}」面板',
      tone: ToastTone.info,
    );
    return;
  }

  final navKind = preferredNavKind ??
      (plugin.clientPanelIds.isNotEmpty ? 'panel' : 'plugin');
  final navTarget = preferredNavTarget ??
      (navKind == 'panel' && plugin.clientPanelIds.isNotEmpty
          ? plugin.clientPanelIds.first
          : (navKind == 'settings' && plugin.clientSettingsSectionIds.isNotEmpty
              ? plugin.clientSettingsSectionIds.first
              : plugin.id));

  final title = navKind == 'panel'
      ? plugin.name
      : (navKind == 'settings' ? '${plugin.name} · 设置' : '${plugin.name} · 插件界面');

  Navigator.of(context).push(
    GrassBagPageRoute<void>(
      builder: (_) => OfficialWebPage(
        hostName: state.activeHost.name,
        customTitle: title,
        navKind: navKind,
        navTarget: navTarget,
      ),
    ),
  );
}

/// Full-featured Plugin Detail Page:
/// - Real `meta.icon`, localized title/description, version, badges, switch, update & uninstall
/// - Prominent Interactive UI launch card for web-client & SDUI plugins
/// - Matched native structured settings namespaces
/// - Per-component `RowsSection` with live `fiberPhase` status, diagnostics, and per-row toggles
/// - Localized README Markdown viewer (`pluginManager/readBundleDetail`)
/// - Available versions & in-place version switcher (`pluginManager/listVersions`)
class PluginDetailPage extends ConsumerStatefulWidget {
  const PluginDetailPage({
    super.key,
    required this.pluginId,
    this.initialPlugin,
  });

  final String pluginId;
  final PluginItem? initialPlugin;

  @override
  ConsumerState<PluginDetailPage> createState() => _PluginDetailPageState();
}

class _PluginDetailPageState extends ConsumerState<PluginDetailPage> {
  PluginBundleDetail? _readme;
  bool _loadingReadme = true;
  List<String> _versions = const [];
  bool _loadingVersions = false;
  bool _versionsChecked = false;
  bool _busyAction = false;
  final Set<String> _busyRows = <String>{};

  @override
  void initState() {
    super.initState();
    unawaited(_loadReadme());
  }

  Future<void> _loadReadme({bool refresh = false}) async {
    setState(() => _loadingReadme = true);
    final detail = await ref.read(appProvider.notifier).fetchPluginBundleDetail(
          widget.pluginId,
          refresh: refresh,
        );
    if (!mounted) return;
    setState(() {
      _readme = detail;
      _loadingReadme = false;
    });
  }

  Future<void> _loadVersions() async {
    setState(() => _loadingVersions = true);
    final list = await ref.read(appProvider.notifier).listPluginVersions(widget.pluginId);
    if (!mounted) return;
    setState(() {
      _versions = list;
      _loadingVersions = false;
      _versionsChecked = true;
    });
  }

  Future<void> _confirmUninstall(PluginItem plugin) async {
    final confirmed = await showGrassBagConfirmDialog(
      context,
      title: '卸载插件',
      message: '确定卸载「${plugin.name}」(${plugin.id})？卸载后可随时在插件市场重新安装。',
      confirmLabel: '卸载',
      isDestructive: true,
      icon: CupertinoIcons.trash,
    );
    if (!confirmed || !mounted) return;
    setState(() => _busyAction = true);
    await ref.read(appProvider.notifier).removePluginBundle(plugin.id);
    if (!mounted) return;
    setState(() => _busyAction = false);
    if (!ref.read(appProvider).plugins.any((p) => p.id == plugin.id && p.installed)) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final slice = ref.watch(
      appProvider.select(
        (s) => (
          plugin: s.plugins.where((p) => p.id == widget.pluginId).firstOrNull,
          dshNamespaces: s.effectiveDshNamespaces,
          glassTier: s.glassTier,
          isLocalHost: s.activeHost.isLocal,
          isConnected: s.connectionPhase == ConnectionPhase.connected,
          kernel: s.kernel,
        ),
      ),
    );
    final plugin = slice.plugin ?? widget.initialPlugin;
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final metrics = GbViewportMetrics.of(context);
    final topPad = metrics.effectiveTopInset;
    final botPad = metrics.bottomSafeInset;
    final isWide = MediaQuery.sizeOf(context).width >= 760;

    if (plugin == null) {
      return GrassBagGlassPage(
        child: Scaffold(
          backgroundColor: Colors.transparent,
          body: Stack(
            children: [
              Center(
                child: Text('未找到插件 ${widget.pluginId}', style: TextStyle(color: t.text2)),
              ),
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: GrassBagUnifiedHeader(
                  title: '插件详情',
                  tier: slice.glassTier,
                  onBack: () => Navigator.of(context).pop(),
                ),
              ),
            ],
          ),
        ),
      );
    }

    final matchedNamespaces = slice.kernel.capabilities.schemaSettings
        ? matchPluginNamespaces(plugin, slice.dshNamespaces, kernel: slice.kernel)
        : const <DshSettingsNamespace>[];
    final failedRows = plugin.rows.where((r) => r.fiberPhase == 'failed').toList(growable: false);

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
                      await ctrl.refreshPluginsAndCordis(silent: true);
                      await _loadReadme(refresh: true);
                    },
                    child: CustomScrollView(
                      physics: const BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics()),
                      slivers: [
                        SliverPadding(
                          padding: EdgeInsets.fromLTRB(16, topPad + 76, 16, 44 + botPad),
                          sliver: SliverList.list(
                            children: [
                              // 1. Hero header card
                              _buildHeroCard(
                                context,
                                plugin,
                                slice.glassTier,
                                slice.isLocalHost,
                                slice.kernel,
                                t,
                                ctrl,
                              ),
                              const SizedBox(height: 14),

                              // 2. Bundle / Row Error Diagnostic Banner
                              if (plugin.hasError || failedRows.isNotEmpty) ...[
                                GrassBagStatusBanner(
                                  tone: GrassBagBannerTone.error,
                                  icon: CupertinoIcons.exclamationmark_octagon_fill,
                                  title: plugin.errorCode != null
                                      ? '插件状态异常 (${plugin.errorCode})'
                                      : '${failedRows.length} 个组件运行失败',
                                  message: plugin.errorDiagnostic ??
                                      failedRows.map((r) => '${r.displayTitle}: ${r.diagnostic ?? 'failed'}').join('\n'),
                                  borderRadius: 18,
                                  padding: const EdgeInsets.all(12),
                                ),
                                const SizedBox(height: 14),
                              ],

                              // 3. Interactive UI Launch Card (for UI-bearing plugins!)
                              if (plugin.hasInteractiveUi) ...[
                                _buildInteractiveUiCard(
                                  context,
                                  plugin,
                                  slice.glassTier,
                                  slice.isLocalHost,
                                  slice.kernel,
                                  t,
                                ),
                                const SizedBox(height: 14),
                              ],

                              // 4. Native Schemastery Configuration Namespaces
                              if (matchedNamespaces.isNotEmpty) ...[
                                GrassBagGroupedSection(
                                  header: '原生参数配置 (${matchedNamespaces.length})',
                                  dividerIndent: 56,
                                  children: [
                                    for (final ns in matchedNamespaces)
                                      GrassBagListTile(
                                        leading: GrassBagSquircleIcon(
                                          icon: CupertinoIcons.slider_horizontal_3,
                                          color: t.primary,
                                          size: 32,
                                          iconSize: 15,
                                        ),
                                        title: Text(ns.title, style: TextStyle(fontWeight: FontWeight.w600, color: t.text)),
                                        subtitle: Text(ns.ns, style: TextStyle(fontFamily: 'monospace', fontSize: 11.5, color: t.text3)),
                                        showChevron: true,
                                        onTap: () => showDshNamespaceEditorSheet(context, ref, ns),
                                      ),
                                  ],
                                ),
                                const SizedBox(height: 16),
                              ],

                              // 5. Component Rows (`RowsSection`)
                              if (plugin.rows.isNotEmpty) ...[
                                GrassBagGroupedSection(
                                  header: '包含组件与运行状态 (${plugin.rows.length})',
                                  dividerIndent: 52,
                                  children: [
                                    for (final row in plugin.rows)
                                      _buildComponentRowTile(row, slice.glassTier, t, ctrl),
                                  ],
                                ),
                                const SizedBox(height: 16),
                              ],

                              // 6. Localized README / Documentation
                              _buildReadmeSection(plugin, slice.glassTier, t),
                              const SizedBox(height: 16),

                              // 7. Versions & Updates
                              if (plugin.installed && (plugin.updateKind != null || plugin.isThirdParty)) ...[
                                _buildVersionsSection(plugin, slice.glassTier, t, ctrl),
                                const SizedBox(height: 16),
                              ],

                              // 8. Package Source & Metadata
                              _buildMetadataSection(plugin, t, ctrl),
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
                title: plugin.name,
                subtitle: plugin.version.isNotEmpty ? 'v${plugin.version}' : plugin.id,
                tier: slice.glassTier,
                scrollProgressListenable: scrollProgress,
                onBack: () => Navigator.of(context).pop(),
                trailing: GrassBagGlassCircleButton(
                  icon: CupertinoIcons.refresh,
                  tooltip: '刷新插件详情',
                  tier: slice.glassTier,
                  useOwnLayer: false,
                  onTap: () async {
                    await ctrl.refreshPluginsAndCordis(silent: true);
                    await _loadReadme(refresh: true);
                  },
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

  Widget _buildHeroCard(
    BuildContext context,
    PluginItem plugin,
    GrassBagGlassTier tier,
    bool isLocalHost,
    AgentKernelPort kernel,
    GrassBagTokens t,
    GrassBagController ctrl,
  ) {
    return GrassBagCard(
      borderRadius: 22,
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              PluginIconAvatar(
                iconDataUrl: plugin.iconDataUrl,
                hasUi: plugin.hasInteractiveUi,
                official: plugin.official,
                enabled: plugin.enabled,
                hasError: plugin.hasError,
                size: 52,
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      plugin.name,
                      style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: t.text, height: 1.2),
                    ),
                    const SizedBox(height: 4),
                    GestureDetector(
                      onTap: () {
                        Clipboard.setData(ClipboardData(text: plugin.id));
                        ctrl.showToast('已复制包名 ${plugin.id}');
                      },
                      child: Text(
                        plugin.id,
                        style: TextStyle(fontFamily: 'monospace', fontSize: 12, color: t.text3),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        if (plugin.version.isNotEmpty)
                          _BadgeChip(label: 'v${plugin.version}', color: t.text2),
                        _BadgeChip(
                          label: plugin.official ? '官方扩展' : '第三方插件',
                          color: plugin.official ? t.primary : t.ok,
                          bg: plugin.official ? t.primarySoft : t.okSoft,
                        ),
                        if (plugin.hasInteractiveUi)
                          _BadgeChip(
                            label: '有交互界面',
                            color: t.dusk,
                            bg: t.dusk.withValues(alpha: t.isDark ? 0.24 : 0.14),
                          ),
                        if (plugin.isManagementRequired)
                          _BadgeChip(label: '核心管理保护', color: t.warn, bg: t.warnSoft)
                        else if (!plugin.installed)
                          _BadgeChip(label: '未安装（按需）', color: t.text2)
                        else
                          _BadgeChip(
                            label: plugin.enabled ? '已启用' : '已停用',
                            color: plugin.enabled ? t.ok : t.text3,
                            bg: plugin.enabled ? t.okSoft : null,
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (plugin.desc.isNotEmpty) ...[
            const SizedBox(height: 12),
            Text(
              plugin.desc,
              style: TextStyle(fontSize: 13.5, color: t.text2, height: 1.48),
            ),
          ],
          const SizedBox(height: 14),
          Divider(height: 0.6, color: t.sep),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: Wrap(
              spacing: 8,
              runSpacing: 10,
              crossAxisAlignment: WrapCrossAlignment.center,
              alignment: WrapAlignment.spaceBetween,
              children: [
                if (plugin.isOnDemandAvailable)
                  SizedBox(
                    width: double.infinity,
                    child: GrassBagPrimaryGlassButton(
                      label: _busyAction ? '正在安装…' : '立即安装此扩展',
                      icon: CupertinoIcons.cloud_download_fill,
                      height: 40,
                      tier: tier,
                      enabled: !_busyAction && ref.read(appProvider).isDshConnected,
                      onTap: (_busyAction || !ref.read(appProvider).isDshConnected)
                          ? null
                          : () async {
                              setState(() => _busyAction = true);
                              await ctrl.installPluginWithLogs(plugin.installSpec ?? plugin.id);
                              if (mounted) setState(() => _busyAction = false);
                            },
                    ),
                  )
                else ...[
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        plugin.isManagementRequired
                            ? '必选组件'
                            : (plugin.enabled ? '已启用' : '已关闭'),
                        style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: t.text),
                      ),
                      const SizedBox(width: 8),
                      if (!plugin.isManagementRequired)
                        GrassBagGlassSwitch(
                          value: plugin.enabled,
                          tier: tier,
                          onChanged: (_busyAction || !ref.read(appProvider).isDshConnected)
                              ? null
                              : (_) async {
                                  setState(() => _busyAction = true);
                                  await ctrl.togglePlugin(plugin.id);
                                  if (mounted) setState(() => _busyAction = false);
                                },
                        ),
                    ],
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (plugin.updateKind != null ||
                          plugin.isThirdParty ||
                          plugin.updateAvailable ||
                          (kernel.isBridgePlugin(plugin.id) && !isLocalHost)) ...[
                        GrassBagSecondaryGlassButton(
                          label: _busyAction
                              ? '处理中…'
                              : (plugin.updateAvailable && plugin.latestVersion != null
                                  ? '更新至 v${plugin.latestVersion}'
                                  : '更新'),
                          icon: CupertinoIcons.arrow_up_circle,
                          height: 36,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          tier: tier,
                          insideGlass: true,
                          accentForeground: true,
                          enabled: !_busyAction && ref.read(appProvider).isDshConnected,
                          onTap: (_busyAction || !ref.read(appProvider).isDshConnected)
                              ? null
                              : () async {
                                  setState(() => _busyAction = true);
                                  await ctrl.updatePluginBundle(
                                    plugin.id,
                                    version: (plugin.updateAvailable && plugin.latestVersion != null)
                                        ? plugin.latestVersion!
                                        : 'latest',
                                  );
                                  if (mounted) setState(() => _busyAction = false);
                                },
                        ),
                        if (plugin.removable) const SizedBox(width: 8),
                      ],
                      if (plugin.removable)
                        GrassBagSecondaryGlassButton(
                          label: '卸载',
                          icon: CupertinoIcons.trash,
                          height: 36,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          tier: tier,
                          insideGlass: true,
                          destructive: true,
                          enabled: !_busyAction && ref.read(appProvider).isDshConnected,
                          onTap: (_busyAction || !ref.read(appProvider).isDshConnected)
                              ? null
                              : () => _confirmUninstall(plugin),
                        ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildInteractiveUiCard(
    BuildContext context,
    PluginItem plugin,
    GrassBagGlassTier tier,
    bool isLocalHost,
    AgentKernelPort kernel,
    GrassBagTokens t,
  ) {
    final supportsSdui = kernel.capabilities.sduiExtensions;
    final slotLabels = <String>[
      if (supportsSdui && plugin.sduiViewIds.isNotEmpty) 'SDUI 原生交互面板',
      if (plugin.clientPanelIds.isNotEmpty) '侧边栏独立面板 (${plugin.clientPanelIds.join(', ')})',
      if (plugin.clientSlots.contains('plugins.bundle.config') || plugin.clientSlots.contains('plugins.row.config'))
        '插件内嵌配置页',
      if (plugin.clientSettingsSectionIds.isNotEmpty) '设置页专属分区',
      if (plugin.clientSlots.any((s) => s.startsWith('chat.') || s.startsWith('header.'))) '对话工作台增强 UI',
    ];

    return GrassBagCard(
      borderRadius: 20,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              GrassBagSquircleIcon(
                icon: CupertinoIcons.macwindow,
                color: t.primary,
                size: 36,
                iconSize: 18,
                filled: true,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '插件交互界面',
                      style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: t.text),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      slotLabels.isNotEmpty
                          ? slotLabels.join(' · ')
                          : '该插件包含 Web 客户端交互组件，可在手机端直接操作',
                      style: TextStyle(fontSize: 12.5, color: t.text2, height: 1.35),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (supportsSdui && plugin.sduiViewIds.isNotEmpty)
                GrassBagPrimaryGlassButton(
                  label: '打开原生面板 (SDUI)',
                  icon: CupertinoIcons.sparkles,
                  height: 38,
                  tier: tier,
                  onTap: () => launchPluginInteractiveUi(
                    context,
                    ref,
                    plugin,
                    preferredNavKind: 'sdui',
                  ),
                ),
              if (plugin.clientPanelIds.isNotEmpty)
                GrassBagPrimaryGlassButton(
                  label: '打开独立面板',
                  icon: CupertinoIcons.rectangle_on_rectangle_angled,
                  height: 38,
                  tier: tier,
                  onTap: () => launchPluginInteractiveUi(
                    context,
                    ref,
                    plugin,
                    preferredNavKind: 'panel',
                    preferredNavTarget: plugin.clientPanelIds.first,
                  ),
                ),
              if (plugin.hasClientUi)
                GrassBagSecondaryGlassButton(
                  label: plugin.clientPanelIds.isEmpty ? '打开插件交互界面' : '打开插件 Web 详情与配置',
                  icon: CupertinoIcons.globe,
                  height: 38,
                  tier: tier,
                  insideGlass: true,
                  accentForeground: true,
                  onTap: () => launchPluginInteractiveUi(
                    context,
                    ref,
                    plugin,
                    preferredNavKind: 'plugin',
                    preferredNavTarget: plugin.id,
                  ),
                ),
              if (plugin.clientSettingsSectionIds.isNotEmpty)
                GrassBagSecondaryGlassButton(
                  label: '打开设置分区 (Web)',
                  icon: CupertinoIcons.settings,
                  height: 38,
                  tier: tier,
                  insideGlass: true,
                  onTap: () => launchPluginInteractiveUi(
                    context,
                    ref,
                    plugin,
                    preferredNavKind: 'settings',
                    preferredNavTarget: plugin.clientSettingsSectionIds.first,
                  ),
                ),
            ],
          ),
          if (isLocalHost && plugin.hasClientUi) ...[
            const SizedBox(height: 8),
            Text(
              '提示：本机引擎首次打开 Web 插件界面时将自动按需激活 WebUI，平时保持极速精简启动。',
              style: TextStyle(fontSize: 11.5, color: t.text3),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildComponentRowTile(
    PluginRowItem row,
    GrassBagGlassTier tier,
    GrassBagTokens t,
    GrassBagController ctrl,
  ) {
    final (Color dotColor, String phaseLabel) = switch (row.fiberPhase) {
      'active' => (t.ok, '运行中'),
      'loading' => (t.primary, '加载中'),
      'pending' => (t.warn, '待启动'),
      'failed' => (t.err, '失败'),
      'unloading' => (t.warn, '卸载中'),
      _ => (t.text3, row.enabled ? '就绪' : '已停用'),
    };
    final busy = row.entryId != null && _busyRows.contains(row.entryId);

    return GrassBagListTile(
      leading: Padding(
        padding: const EdgeInsets.only(left: 6),
        child: DecoratedBox(
          decoration: ShapeDecoration(
            color: dotColor,
            shape: const CircleBorder(),
          ),
          child: const SizedBox(width: 9, height: 9),
        ),
      ),
      title: Row(
        children: [
          Flexible(
            child: Text(
              row.displayTitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontWeight: FontWeight.w600, color: t.text),
            ),
          ),
          const SizedBox(width: 6),
          _BadgeChip(
            label: phaseLabel,
            color: dotColor,
            bg: dotColor.withValues(alpha: t.isDark ? 0.20 : 0.13),
          ),
        ],
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (row.moduleName.isNotEmpty)
            Text(
              row.moduleName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontFamily: 'monospace', fontSize: 11, color: t.text3),
            ),
          if (row.desc.isNotEmpty)
            Text(row.desc, maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12.5, color: t.text2)),
          if (row.diagnostic != null && row.diagnostic!.trim().isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                row.diagnostic!.trim(),
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11.5, color: t.err),
              ),
            ),
        ],
      ),
      trailing: row.canToggle
          ? GrassBagGlassSwitch(
              value: row.enabled,
              tier: tier,
              onChanged: busy
                  ? null
                  : (next) async {
                      final eid = row.entryId!;
                      setState(() => _busyRows.add(eid));
                      await ctrl.togglePluginRow(eid, next);
                      if (mounted) setState(() => _busyRows.remove(eid));
                    },
            )
          : null,
    );
  }

  Widget _buildReadmeSection(PluginItem plugin, GrassBagGlassTier tier, GrassBagTokens t) {
    return GrassBagCard(
      borderRadius: 20,
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(CupertinoIcons.doc_text_fill, size: 16, color: t.primary),
              const SizedBox(width: 8),
              Text(
                '插件说明文档',
                style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700, color: t.text),
              ),
              const Spacer(),
              if (!_loadingReadme)
                Semantics(
                  button: true,
                  label: '刷新文档',
                  child: GrassBagSpringTap(
                    haptic: true,
                    enablePointerGlow: false,
                    onTap: () => _loadReadme(refresh: true),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Text(
                        '刷新文档',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: t.primary,
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 10),
          if (_loadingReadme)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 20),
              child: Center(child: GrassBagActivityIndicator(radius: 10, color: t.primary)),
            )
          else if (_readme != null && _readme!.hasMarkdown)
            PluginReadmeMarkdownView(
              markdown: _readme!.markdown,
              bundleName: widget.pluginId,
              documentPath: _readme!.path.isEmpty ? 'README.md' : _readme!.path,
            )
          else
            Text(
              '该插件包未提供 README 详情文档。',
              style: TextStyle(fontSize: 13, color: t.text3),
            ),
        ],
      ),
    );
  }

  Widget _buildVersionsSection(
    PluginItem plugin,
    GrassBagGlassTier tier,
    GrassBagTokens t,
    GrassBagController ctrl,
  ) {
    return GrassBagCard(
      borderRadius: 20,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(CupertinoIcons.tag_fill, size: 15, color: t.primary),
              const SizedBox(width: 8),
              Text(
                '版本与更新',
                style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700, color: t.text),
              ),
              const Spacer(),
              GrassBagSecondaryGlassButton(
                label: _loadingVersions ? '查询中…' : '检查可用版本',
                height: 30,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                tier: tier,
                insideGlass: true,
                accentForeground: true,
                onTap: _loadingVersions ? null : _loadVersions,
              ),
            ],
          ),
          if (_versionsChecked) ...[
            const SizedBox(height: 10),
            if (_versions.isEmpty)
              Text('未在当前仓库查到更多历史版本。', style: TextStyle(fontSize: 12.5, color: t.text3))
            else
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final v in _versions.take(12))
                    GrassBagSpringTap(
                      enabled: !(_busyAction || v == plugin.version || !ref.read(appProvider).isDshConnected),
                      haptic: true,
                      enablePointerGlow: false,
                      onTap: () async {
                        if (_busyAction || v == plugin.version || !ref.read(appProvider).isDshConnected) {
                          return;
                        }
                        final ok = await showGrassBagConfirmDialog(
                          context,
                          title: '切换插件版本至 v$v？',
                          message: '将把「${plugin.name}」从 v${plugin.version.isNotEmpty ? plugin.version : '当前'} 切换为 v$v。',
                          confirmLabel: '确认切换',
                        );
                        if (!ok || !mounted) return;
                        setState(() => _busyAction = true);
                        await ctrl.updatePluginBundle(plugin.id, version: v);
                        if (mounted) setState(() => _busyAction = false);
                      },
                      child: _PluginInnerWell(
                        borderRadius: 11,
                        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
                        tintColor: v == plugin.version ? t.primary : null,
                        child: Text(
                          v == plugin.version ? 'v$v (当前)' : 'v$v',
                          style: TextStyle(
                            fontSize: 12,
                            fontFamily: 'monospace',
                            fontWeight: FontWeight.w600,
                            color: v == plugin.version ? t.onPrimary : t.text,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
          ],
        ],
      ),
    );
  }

  Widget _buildMetadataSection(PluginItem plugin, GrassBagTokens t, GrassBagController ctrl) {
    final rows = <(String, String)>[
      ('包名', plugin.id),
      if (plugin.version.isNotEmpty) ('版本', 'v${plugin.version}'),
      ('可用性', plugin.availability),
      if (plugin.source != null && plugin.source!.isNotEmpty) ('来源', plugin.source!),
      if (plugin.updateKind != null && plugin.updateKind!.isNotEmpty) ('更新方式', plugin.updateKind!),
      if (plugin.clientPlatform != null) ('前端界面平台', plugin.clientPlatform!),
      if (plugin.clientSlots.isNotEmpty) ('挂载 UI 插槽', plugin.clientSlots.join(', ')),
      if (plugin.overrides.isNotEmpty) ('覆盖模块', plugin.overrides.join(', ')),
    ];

    return GrassBagGroupedSection(
      header: '包元信息',
      children: [
        for (final item in rows)
          GrassBagListTile(
            title: Text(item.$1, style: TextStyle(fontSize: 13.5, color: t.text2)),
            trailing: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 210),
              child: Text(
                item.$2,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.right,
                style: TextStyle(fontFamily: 'monospace', fontSize: 12, color: t.text),
              ),
            ),
            onTap: () {
              Clipboard.setData(ClipboardData(text: item.$2));
              ctrl.showToast('已复制 ${item.$1}');
            },
          ),
      ],
    );
  }
}

/// Borderless recessed inner well tailored for nesting inside [GrassBagCard].
/// Uses [GrassBagFresnelGlassSurface] (`innerWell: true`) in Liquid/Frosted and
/// High Contrast modes, and a pure borderless [ShapeDecoration] in Solid mode
/// so no second wireframe outline leaks inside the parent card's hairline edge.
class _PluginInnerWell extends StatelessWidget {
  const _PluginInnerWell({
    required this.child,
    this.borderRadius = 12,
    this.isPill = false,
    this.padding,
    this.width,
    this.height,
    this.alignment,
    this.tintColor,
    this.clipBehavior = Clip.none,
  });

  final Widget child;
  final double borderRadius;
  final bool isPill;
  final EdgeInsetsGeometry? padding;
  final double? width;
  final double? height;
  final AlignmentGeometry? alignment;
  final Color? tintColor;
  final Clip clipBehavior;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final highContrast = MediaQuery.highContrastOf(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;

    if (!isSolid || highContrast) {
      return GrassBagFresnelGlassSurface(
        borderRadius: borderRadius,
        isPill: isPill,
        innerWell: true,
        elevated: false,
        paintTopSheen: false,
        padding: padding,
        width: width,
        height: height,
        alignment: alignment,
        tintColor: tintColor,
        clipBehavior: clipBehavior,
        child: child,
      );
    }

    final solidColor = tintColor ??
        (t.isDark ? Colors.white.withValues(alpha: 0.085) : const Color(0x0F122436));
    final ShapeBorder shape = isPill
        ? const StadiumBorder()
        : RoundedSuperellipseBorder(borderRadius: BorderRadius.circular(borderRadius));
    Widget body = (padding != null || alignment != null || width != null || height != null)
        ? Container(
            width: width,
            height: height,
            padding: padding,
            alignment: alignment,
            child: child,
          )
        : child;
    if (clipBehavior != Clip.none) {
      body = isPill
          ? ClipRRect(
              borderRadius: BorderRadius.circular(999),
              clipBehavior: clipBehavior,
              child: body,
            )
          : ClipRSuperellipse(
              borderRadius: BorderRadius.circular(borderRadius),
              clipBehavior: clipBehavior,
              child: body,
            );
    }
    return DecoratedBox(
      decoration: ShapeDecoration(color: solidColor, shape: shape),
      child: body,
    );
  }
}

class _BadgeChip extends StatelessWidget {
  const _BadgeChip({
    required this.label,
    required this.color,
    this.bg,
  });

  final String label;
  final Color color;
  final Color? bg;

  @override
  Widget build(BuildContext context) {
    return _PluginInnerWell(
      isPill: true,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
      tintColor: bg,
      child: Text(
        label,
        style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: color),
      ),
    );
  }
}

/// Crisp, dependency-free Markdown viewer tailored for Plugin README & Market Detail docs.
class PluginReadmeMarkdownView extends StatefulWidget {
  const PluginReadmeMarkdownView({
    super.key,
    required this.markdown,
    this.bundleName,
    this.documentPath = 'README.md',
  });

  final String markdown;
  final String? bundleName;
  final String documentPath;

  @override
  State<PluginReadmeMarkdownView> createState() => _PluginReadmeMarkdownViewState();
}

class _PluginReadmeMarkdownViewState extends State<PluginReadmeMarkdownView> {
  final List<TapGestureRecognizer> _recognizers = <TapGestureRecognizer>[];

  void _clearRecognizers() {
    for (final r in _recognizers) {
      r.dispose();
    }
    _recognizers.clear();
  }

  @override
  void dispose() {
    _clearRecognizers();
    super.dispose();
  }

  Future<void> _openReadmeUrl(String rawUrl) async {
    final trimmed = rawUrl.trim();
    final parsed = Uri.tryParse(trimmed);
    if (parsed == null || (parsed.scheme != 'http' && parsed.scheme != 'https')) {
      await Clipboard.setData(ClipboardData(text: trimmed));
      if (!mounted) return;
      ProviderScope.containerOf(context, listen: false)
          .read(appProvider.notifier)
          .showToast('已复制链接：$trimmed', tone: ToastTone.info);
      return;
    }
    var opened = await GrassBagNativeBridge.instance.openExternalUrl(parsed.toString());
    if (!opened) {
      opened = openUrlInNewTab(parsed.toString());
    }
    if (!opened && mounted) {
      await Clipboard.setData(ClipboardData(text: parsed.toString()));
      if (!mounted) return;
      ProviderScope.containerOf(context, listen: false)
          .read(appProvider.notifier)
          .showToast('已复制文档链接：${parsed.toString()}', tone: ToastTone.ok);
    }
  }

  @override
  Widget build(BuildContext context) {
    _clearRecognizers();
    final t = GrassBagTokens.of(context);
    final isSolid = resolveAmbientGlassTier(context) == GrassBagGlassTier.solid;
    final codeBlockBg = isSolid
        ? t.codeBg
        : t.codeBg.withValues(alpha: t.isDark ? 0.72 : 0.85);
    final lines = widget.markdown.replaceAll('\r\n', '\n').split('\n');
    final blocks = <Widget>[];

    int i = 0;
    while (i < lines.length) {
      final raw = lines[i];
      final trimmed = raw.trim();
      if (trimmed.isEmpty) {
        i++;
        continue;
      }

      // Fenced code block
      if (trimmed.startsWith('```')) {
        final codeLines = <String>[];
        i++;
        while (i < lines.length && !lines[i].trim().startsWith('```')) {
          codeLines.add(lines[i]);
          i++;
        }
        if (i < lines.length) i++;
        final codeText = codeLines.join('\n');
        blocks.add(
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: _PluginInnerWell(
              borderRadius: 12,
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              clipBehavior: Clip.antiAlias,
              tintColor: codeBlockBg,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: SelectableText(
                  codeText,
                  contextMenuBuilder: buildGrassBagEditableContextMenu,
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 12,
                    color: t.codeFg,
                    height: 1.48,
                  ),
                ),
              ),
            ),
          ),
        );
        continue;
      }

      // Headings
      final hMatch = RegExp(r'^(#{1,4})\s+(.+)$').firstMatch(trimmed);
      if (hMatch != null) {
        final level = hMatch.group(1)!.length;
        final text = hMatch.group(2)!.trim();
        final size = switch (level) {
          1 => 17.5,
          2 => 15.5,
          3 => 14.2,
          _ => 13.5,
        };
        blocks.add(
          Padding(
            padding: EdgeInsets.only(top: blocks.isEmpty ? 0 : 12, bottom: 4),
            child: Text(
              text,
              style: TextStyle(fontSize: size, fontWeight: FontWeight.w700, color: t.text, height: 1.3),
            ),
          ),
        );
        i++;
        continue;
      }

      // Horizontal rule
      if (RegExp(r'^(-{3,}|\*{3,}|_{3,})$').hasMatch(trimmed)) {
        blocks.add(Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Divider(height: 0.6, color: t.sep),
        ));
        i++;
        continue;
      }

      // Blockquote
      if (trimmed.startsWith('>')) {
        final quoteLines = <String>[];
        while (i < lines.length && lines[i].trim().startsWith('>')) {
          quoteLines.add(lines[i].trim().replaceFirst(RegExp(r'^>\s?'), ''));
          i++;
        }
        blocks.add(
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 5),
            child: _PluginInnerWell(
              borderRadius: 12,
              width: double.infinity,
              clipBehavior: Clip.antiAlias,
              child: Stack(
                children: [
                  Positioned(
                    left: 8,
                    top: 8,
                    bottom: 8,
                    width: 3,
                    child: DecoratedBox(
                      decoration: ShapeDecoration(
                        color: t.primary.withValues(alpha: t.isDark ? 0.85 : 0.78),
                        shape: const StadiumBorder(),
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(19, 8, 12, 8),
                    child: Text(
                      quoteLines.join('\n'),
                      style: TextStyle(fontSize: 13, color: t.text2, height: 1.48),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
        continue;
      }

      // Standalone Markdown image `![alt](url_or_relative_path)`
      final imgMatch = RegExp(r'^!\[([^\]]*)\]\(([^)\s]+)\)$').firstMatch(trimmed);
      if (imgMatch != null) {
        final alt = imgMatch.group(1)!.trim();
        final target = imgMatch.group(2)!.trim();
        blocks.add(
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: _PluginReadmeImageBlock(
              target: target,
              altText: alt,
              bundleName: widget.bundleName,
              documentPath: widget.documentPath,
            ),
          ),
        );
        i++;
        continue;
      }

      // Bullet / numbered list
      final listMatch = RegExp(r'^([-*+]|\d+\.)\s+(.+)$').firstMatch(trimmed);
      if (listMatch != null) {
        final marker = listMatch.group(1)!;
        final itemText = listMatch.group(2)!;
        blocks.add(
          Padding(
            padding: const EdgeInsets.only(left: 4, top: 2, bottom: 2),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  marker.endsWith('.') ? '$marker ' : '• ',
                  style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: t.primary, height: 1.45),
                ),
                Expanded(child: _buildInlineRichText(itemText, t)),
              ],
            ),
          ),
        );
        i++;
        continue;
      }

      // Paragraph
      final para = <String>[trimmed];
      i++;
      while (i < lines.length) {
        final next = lines[i].trim();
        if (next.isEmpty ||
            next.startsWith('#') ||
            next.startsWith('```') ||
            next.startsWith('>') ||
            RegExp(r'^([-*+]|\d+\.)\s+').hasMatch(next)) {
          break;
        }
        para.add(next);
        i++;
      }
      blocks.add(
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: _buildInlineRichText(para.join(' '), t),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: blocks,
    );
  }

  Widget _buildInlineRichText(String text, GrassBagTokens t) {
    final spans = <InlineSpan>[];
    final tokenRe = RegExp(r'`([^`]+)`|\*\*([^*]+)\*\*|\[([^\]]+)\]\(([^)]+)\)');
    int cursor = 0;
    for (final m in tokenRe.allMatches(text)) {
      if (m.start > cursor) {
        spans.add(TextSpan(text: text.substring(cursor, m.start)));
      }
      if (m.group(1) != null) {
        spans.add(
          TextSpan(
            text: ' ${m.group(1)!} ',
            style: TextStyle(
              fontFamily: 'monospace',
              fontSize: 12,
              backgroundColor: t.fill2,
              color: t.isDark ? t.primaryHi : t.primary,
            ),
          ),
        );
      } else if (m.group(2) != null) {
        spans.add(
          TextSpan(
            text: m.group(2)!,
            style: TextStyle(fontWeight: FontWeight.w700, color: t.text),
          ),
        );
      } else if (m.group(3) != null) {
        final linkUrl = m.group(4) ?? '';
        TapGestureRecognizer? rec;
        if (linkUrl.trim().isNotEmpty) {
          rec = TapGestureRecognizer()..onTap = () => unawaited(_openReadmeUrl(linkUrl));
          _recognizers.add(rec);
        }
        spans.add(
          TextSpan(
            text: m.group(3)!,
            recognizer: rec,
            style: TextStyle(
              color: t.primary,
              fontWeight: FontWeight.w500,
              decoration: TextDecoration.underline,
            ),
          ),
        );
      }
      cursor = m.end;
    }
    if (cursor < text.length) {
      spans.add(TextSpan(text: text.substring(cursor)));
    }
    return SelectableText.rich(
      TextSpan(
        style: TextStyle(fontSize: 13.5, color: t.text2, height: 1.5),
        children: spans,
      ),
      contextMenuBuilder: buildGrassBagEditableContextMenu,
    );
  }
}

class _PluginReadmeImageBlock extends StatefulWidget {
  const _PluginReadmeImageBlock({
    required this.target,
    required this.altText,
    required this.bundleName,
    required this.documentPath,
  });

  final String target;
  final String altText;
  final String? bundleName;
  final String documentPath;

  @override
  State<_PluginReadmeImageBlock> createState() => _PluginReadmeImageBlockState();
}

class _PluginReadmeImageBlockState extends State<_PluginReadmeImageBlock> {
  Uint8List? _bytes;
  bool _loading = false;

  bool get _isHttp =>
      widget.target.startsWith('http://') || widget.target.startsWith('https://');

  @override
  void initState() {
    super.initState();
    if (!_isHttp) {
      unawaited(_loadAsset());
    }
  }

  @override
  void didUpdateWidget(covariant _PluginReadmeImageBlock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.target != widget.target ||
        oldWidget.bundleName != widget.bundleName ||
        oldWidget.documentPath != widget.documentPath) {
      _bytes = null;
      if (!_isHttp) {
        unawaited(_loadAsset());
      }
    }
  }

  Future<void> _loadAsset() async {
    final raw = widget.target.trim();
    if (raw.startsWith('data:image/')) {
      final comma = raw.indexOf(',');
      if (comma > 0) {
        try {
          final decoded = base64Decode(raw.substring(comma + 1).trim());
          if (mounted && decoded.isNotEmpty) {
            setState(() => _bytes = decoded);
          }
        } catch (_) {}
      }
      return;
    }
    final bundle = widget.bundleName?.trim() ?? '';
    if (bundle.isEmpty) return;
    final cleanRel = raw
        .split('#')
        .first
        .split('?')
        .first
        .replaceFirst(RegExp(r'^\./+'), '');
    if (cleanRel.isEmpty || cleanRel.startsWith('/')) return;
    setState(() => _loading = true);
    final loaded = await ProviderScope.containerOf(context, listen: false)
        .read(appProvider.notifier)
        .readPluginDetailAssetBytes(
          bundle: bundle,
          document: widget.documentPath,
          path: cleanRel,
        );
    if (!mounted) return;
    setState(() {
      _loading = false;
      _bytes = (loaded != null && loaded.isNotEmpty) ? loaded : null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    if (_isHttp) {
      final hdrs = ProviderScope.containerOf(context, listen: false)
          .read(appProvider.notifier)
          .buildActiveHostImageHeaders(widget.target);
      return GestureDetector(
        onTap: () => showImagePreviewDialog(
          context,
          url: widget.target,
          title: widget.altText.isEmpty ? '插件说明图片' : widget.altText,
        ),
        child: ClipRSuperellipse(
          borderRadius: BorderRadius.circular(12),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 220),
            child: Image.network(
              widget.target,
              headers: hdrs,
              fit: BoxFit.contain,
              errorBuilder: (_, __, ___) => _PluginInnerWell(
                borderRadius: 12,
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                child: Text(
                  widget.altText.isEmpty ? widget.target : widget.altText,
                  style: TextStyle(fontSize: 12, color: t.text3),
                ),
              ),
            ),
          ),
        ),
      );
    }
    if (_loading) {
      return _PluginInnerWell(
        height: 96,
        borderRadius: 12,
        alignment: Alignment.center,
        child: GrassBagActivityIndicator(radius: 8, color: t.text3),
      );
    }
    final data = _bytes;
    if (data == null) {
      return _PluginInnerWell(
        borderRadius: 10,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        child: Text(
          widget.altText.isEmpty ? widget.target : widget.altText,
          style: TextStyle(fontSize: 12, color: t.text3),
        ),
      );
    }
    final cleanLower = widget.target.split('?').first.toLowerCase();
    if (cleanLower.endsWith('.svg') || widget.target.startsWith('data:image/svg')) {
      final svgText = utf8.decode(data, allowMalformed: true);
      return ClipRSuperellipse(
        borderRadius: BorderRadius.circular(12),
        child: SizedBox(
          height: 180,
          child: SvgVectorPreviewPane(svgMarkup: svgText, isDark: t.isDark),
        ),
      );
    }
    return GestureDetector(
      onTap: () => showImagePreviewDialog(
        context,
        bytes: data,
        title: widget.altText.isEmpty ? '插件说明图片' : widget.altText,
      ),
      child: ClipRSuperellipse(
        borderRadius: BorderRadius.circular(12),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 220),
          child: Image.memory(
            data,
            fit: BoxFit.contain,
          ),
        ),
      ),
    );
  }
}
