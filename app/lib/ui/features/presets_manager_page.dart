import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/native_bridge.dart';
import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/ui_adapter.dart';
import '../common/archive_preview_utils.dart';
import '../common/grassbag_sheets.dart';
import '../web/web_embed.dart';

/// Full Local Agent Preset Import & Management Page.
class PresetsManagerPage extends ConsumerStatefulWidget {
  const PresetsManagerPage({super.key});

  @override
  ConsumerState<PresetsManagerPage> createState() => _PresetsManagerPageState();
}

class _PresetsManagerPageState extends ConsumerState<PresetsManagerPage> {
  final TextEditingController _searchCtrl = TextEditingController();
  String _query = '';
  bool _exportingAll = false;

  Future<void> _exportAllZip() async {
    if (_exportingAll) return;
    final ctrl = ref.read(appProvider.notifier);
    setState(() => _exportingAll = true);
    try {
      final bytes = await ctrl.exportAllLocalPresetsZip();
      if (!mounted || bytes == null || bytes.isEmpty) return;
      const filename = 'grassbag-presets-export.zip';
      if (GrassBagNativeBridge.instance.hasNativeChannel) {
        final shared = await GrassBagNativeBridge.instance.shareFileBytes(
          bytes: bytes,
          filename: filename,
          mimeType: 'application/zip',
        );
        if (!mounted) return;
        ctrl.showToast(shared ? '已调起系统分享 $filename' : '已导出 $filename (${bytes.length} B)');
      } else {
        final saved = downloadWebBytes(filename, bytes, mimeType: 'application/zip');
        if (saved) {
          ctrl.showToast('已下载 $filename');
        } else {
          ctrl.showToast('已生成预设归档包 (${bytes.length} B)');
        }
      }
    } finally {
      if (mounted) setState(() => _exportingAll = false);
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(ref.read(appProvider.notifier).refreshPresets(silent: true));
      }
    });
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final slice = ref.watch(
      appProvider.select(
        (s) => (
          presets: s.presets,
          activePresetId: s.activePresetId,
          glassTier: s.glassTier,
          connectionPhase: s.connectionPhase,
          isLocalHost: s.activeHost.isLocal,
          isDirectMode: s.activeHost.directMode,
        ),
      ),
    );
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final metrics = GbViewportMetrics.of(context);
    final topPad = metrics.effectiveTopInset;
    final botPad = metrics.bottomSafeInset;
    final isWide = MediaQuery.sizeOf(context).width >= 760;

    final q = _query.trim().toLowerCase();
    final filtered = q.isEmpty
        ? slice.presets
        : slice.presets
            .where(
              (p) =>
                  p.name.toLowerCase().contains(q) ||
                  p.id.toLowerCase().contains(q) ||
                  p.desc.toLowerCase().contains(q),
            )
            .toList(growable: false);

    // Shipped ("内置") presets live in the built-in section even though they are managed locally.
    final localPresets = filtered.where((p) => p.isLocal && !p.bundled).toList(growable: false);
    final bundledPresets = filtered.where((p) => p.bundled).toList(growable: false);
    final otherPresets = filtered.where((p) => !p.isLocal || p.bundled).toList(growable: false);
    final hasPendingRestart = slice.presets.any((p) => p.pendingRestart);
    final connected = slice.connectionPhase == ConnectionPhase.connected;
    final isDirectMode = slice.isDirectMode;

    return GrassBagGlassPage(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: GrassBagScrollProgressHost(
          builder: (context, scrollProgress) => Stack(
            children: [
              Positioned.fill(
              child: Center(
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: isWide ? 720 : double.infinity),
                  child: RefreshIndicator.adaptive(
                    edgeOffset: topPad + 74,
                    onRefresh: () => ctrl.refreshPresets(silent: true),
                    child: CustomScrollView(
                      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                      physics: const BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics()),
                      slivers: [
                        SliverPadding(
                          padding: EdgeInsets.fromLTRB(16, topPad + 76, 16, 40 + botPad),
                          sliver: SliverList.list(
                            children: [
                              if (slice.connectionPhase != ConnectionPhase.connected) ...[
                                GrassBagStatusBanner(
                                  tone: GrassBagBannerTone.warn,
                                  icon: CupertinoIcons.wifi_exclamationmark,
                                  title: '未连接到 DSH 主机',
                                  message: '导入、编辑与切换角色预设需要连接运行中的 DSH 主机。',
                                  borderRadius: 18,
                                  padding: const EdgeInsets.all(12),
                                ),
                                const SizedBox(height: 12),
                              ],
                              if (slice.isDirectMode) ...[
                                const GrassBagStatusBanner(
                                  tone: GrassBagBannerTone.info,
                                  icon: CupertinoIcons.info_circle_fill,
                                  title: '直连模式只读提示',
                                  message: '当前为无助手直连模式，可浏览和切换预设；导入、编辑与导出本地预设需要在宿主机安装 dsh-gbridge 插件。',
                                  borderRadius: 18,
                                  padding: EdgeInsets.all(12),
                                ),
                                const SizedBox(height: 12),
                              ],
                              if (hasPendingRestart) ...[
                                GrassBagStatusBanner(
                                  tone: GrassBagBannerTone.info,
                                  icon: CupertinoIcons.arrow_2_circlepath_circle_fill,
                                  title: '新导入或修改的预设待重启生效',
                                  message: slice.isLocalHost
                                      ? '预设包已写入 DSH 扩展目录，重启本机引擎后即可在对话中立即可用。'
                                      : '预设包已写入目标主机 DSH 扩展目录，在目标主机重启服务后即可在对话中使用。',
                                  borderRadius: 18,
                                  padding: const EdgeInsets.all(12),
                                  trailing: slice.isLocalHost
                                      ? GrassBagSecondaryGlassButton(
                                          label: '立即重启',
                                          height: 30,
                                          padding: const EdgeInsets.symmetric(horizontal: 10),
                                          tier: slice.glassTier,
                                          insideGlass: true,
                                          accentForeground: true,
                                          onTap: () => unawaited(ctrl.restartLocalEngine()),
                                        )
                                      : null,
                                ),
                                const SizedBox(height: 12),
                              ],

                              // Quick-action hero bar (Import local file / Create new preset)
                              _PresetHeroActionsCard(
                                glassTier: slice.glassTier,
                                enabled: slice.connectionPhase == ConnectionPhase.connected && !slice.isDirectMode,
                                canExportAll: localPresets.isNotEmpty || bundledPresets.isNotEmpty,
                                exportingAll: _exportingAll,
                                onImport: () => showImportPresetSheet(context, ref),
                                onCreate: () => showEditLocalPresetSheet(context, ref),
                                onExportAll: _exportAllZip,
                              ),
                              const SizedBox(height: 12),

                              // Search box when >= 4 presets
                              if (slice.presets.length >= 4) ...[
                                GrassBagGlassSearchBar(
                                  controller: _searchCtrl,
                                  tier: slice.glassTier,
                                  placeholder: '筛选预设名称、ID 或描述…',
                                  onChanged: (v) => setState(() => _query = v),
                                ),
                                const SizedBox(height: 14),
                              ],

                              // Local imported / custom presets section
                              GrassBagGroupedSection(
                                header: '本地导入与自定义预设 (${localPresets.length})',
                                footer: localPresets.isEmpty
                                    ? '支持直接导入桌面端导出的 preset-*.zip（如小码酱预设）、DSH 0.2.x 扩展包或单文件 .yml / .json / .md 提示词。'
                                    : null,
                                dividerIndent: 60,
                                children: localPresets.isEmpty
                                    ? [
                                        if (_query.trim().isNotEmpty)
                                          GrassBagListTile(
                                            leading: GrassBagSquircleIcon(
                                              icon: CupertinoIcons.search,
                                              color: t.text3,
                                              size: 34,
                                              iconSize: 16,
                                            ),
                                            title: Text(
                                              '未找到包含「${_query.trim()}」的本地预设',
                                              style: TextStyle(fontWeight: FontWeight.w600, color: t.text2),
                                            ),
                                            subtitle: const Text('轻点清除搜索条件'),
                                            onTap: () {
                                              _searchCtrl.clear();
                                              setState(() => _query = '');
                                            },
                                          )
                                        else
                                          GrassBagListTile(
                                            leading: GrassBagSquircleIcon(
                                              icon: CupertinoIcons.tray_arrow_down_fill,
                                              color: t.primary,
                                              size: 34,
                                              iconSize: 16,
                                            ),
                                            title: Text('还没有本地预设', style: TextStyle(fontWeight: FontWeight.w600, color: t.text)),
                                            subtitle: const Text('点击导入本地 .zip / .yml / .md 预设包或新建自定义预设'),
                                            showChevron: true,
                                            onTap: () {
                                              if (!connected || isDirectMode) {
                                                ctrl.showToast(
                                                  !connected
                                                      ? '请先连接到主机后再导入本地预设'
                                                      : '直连模式暂不支持导入预设，请安装连接助手',
                                                  tone: ToastTone.warn,
                                                );
                                                return;
                                              }
                                              showImportPresetSheet(context, ref);
                                            },
                                          ),
                                      ]
                                    : [
                                        for (final p in localPresets)
                                          _buildPresetRow(
                                            context,
                                            p,
                                            isActive: slice.activePresetId == p.id,
                                            t: t,
                                            ctrl: ctrl,
                                          ),
                                      ],
                              ),
                              const SizedBox(height: 16),

                              // Built-in & plugin-provided presets section
                              GrassBagGroupedSection(
                                header: '内置与插件预设 (${otherPresets.length})',
                                dividerIndent: 60,
                                children: otherPresets.isEmpty
                                    ? [
                                        GrassBagListTile(
                                          title: Text('无匹配的内置预设', style: TextStyle(color: t.text3)),
                                        ),
                                      ]
                                    : [
                                        for (final p in otherPresets)
                                          _buildPresetRow(
                                            context,
                                            p,
                                            isActive: slice.activePresetId == p.id,
                                            t: t,
                                            ctrl: ctrl,
                                          ),
                                      ],
                              ),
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
                title: '预设管理',
                subtitle: bundledPresets.isEmpty
                    ? '${slice.presets.length} 个预设 · ${localPresets.length} 个本地'
                    : '${slice.presets.length} 个预设 · ${localPresets.length} 个本地 · ${bundledPresets.length} 个内置',
                tier: slice.glassTier,
                scrollProgressListenable: scrollProgress,
                onBack: () => Navigator.of(context).pop(),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    GrassBagGlassCircleButton(
                      icon: CupertinoIcons.tray_arrow_down,
                      tooltip: '导入本地预设',
                      tier: slice.glassTier,
                      useOwnLayer: false,
                      onTap: () {
                        if (!connected || isDirectMode) {
                          ctrl.showToast(
                            !connected
                                ? '请先连接到主机后再导入本地预设'
                                : '直连模式暂不支持导入预设，请安装连接助手',
                            tone: ToastTone.warn,
                          );
                          return;
                        }
                        showImportPresetSheet(context, ref);
                      },
                    ),
                    const SizedBox(width: 8),
                    GrassBagGlassCircleButton(
                      icon: CupertinoIcons.add,
                      tooltip: '新建本地预设',
                      tier: slice.glassTier,
                      useOwnLayer: false,
                      onTap: () {
                        if (!connected || isDirectMode) {
                          ctrl.showToast(
                            !connected
                                ? '请先连接到主机后再新建本地预设'
                                : '直连模式暂不支持新建预设，请安装连接助手',
                            tone: ToastTone.warn,
                          );
                          return;
                        }
                        showEditLocalPresetSheet(context, ref);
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

  Widget _buildPresetRow(
    BuildContext context,
    PresetOption p, {
    required bool isActive,
    required GrassBagTokens t,
    required GrassBagController ctrl,
  }) {
    final iconColor = p.isBroken
        ? t.err
        : p.isLocal
            ? t.primary
            : (p.source == 'plugin'
                ? t.ok
                : (t.isDark ? const Color(0xFFA993DE) : const Color(0xFF6B5B8E)));
    final iconData = p.isBroken
        ? CupertinoIcons.exclamationmark_triangle_fill
        : (p.isLocal
            ? CupertinoIcons.sparkles
            : (p.source == 'plugin' ? CupertinoIcons.cube_box_fill : CupertinoIcons.compass_fill));

    return GrassBagListTile(
      leading: GrassBagSquircleIcon(
        icon: iconData,
        color: iconColor,
        size: 36,
        iconSize: 17,
        filled: isActive || p.isDefault,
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
          if (p.isDefault) ...[
            const SizedBox(width: 6),
            _PresetTag(label: '默认', color: t.primary, bg: t.primarySoft),
          ],
          if (p.bundled) ...[
            const SizedBox(width: 5),
            _PresetTag(label: '内置', color: t.primary, bg: t.primarySoft),
          ] else if (p.isLocal) ...[
            const SizedBox(width: 5),
            _PresetTag(label: '本地', color: t.ok, bg: t.okSoft),
          ] else if (p.source == 'plugin') ...[
            const SizedBox(width: 5),
            _PresetTag(label: '插件', color: t.dusk, bg: t.dusk.withValues(alpha: 0.14)),
          ],
          if (p.pendingRestart) ...[
            const SizedBox(width: 5),
            _PresetTag(label: '待重启', color: t.warn, bg: t.warnSoft),
          ],
          if (p.isBroken) ...[
            const SizedBox(width: 5),
            _PresetTag(label: '异常', color: t.err, bg: t.errSoft),
          ],
        ],
      ),
      subtitle: Text(
        p.isBroken
            ? '加载异常：${p.broken}'
            : (p.desc.isNotEmpty
                ? p.desc
                : 'ID: ${p.id}${p.pluginCount != null ? ' · ${p.pluginCount} 个内置模块' : ''}'),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(color: p.isBroken ? t.err : t.text2),
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (isActive)
            Padding(
              padding: const EdgeInsets.only(right: 4),
              child: Icon(CupertinoIcons.checkmark_circle_fill, size: 18, color: t.primary),
            ),
          Icon(CupertinoIcons.chevron_right, size: 15, color: t.text3),
        ],
      ),
      onTap: () => showPresetDetailSheet(context, ref, p),
    );
  }
}

class _PresetHeroActionsCard extends StatelessWidget {
  const _PresetHeroActionsCard({
    required this.glassTier,
    required this.enabled,
    this.canExportAll = false,
    this.exportingAll = false,
    required this.onImport,
    required this.onCreate,
    this.onExportAll,
  });

  final GrassBagGlassTier glassTier;
  final bool enabled;
  final bool canExportAll;
  final bool exportingAll;
  final VoidCallback onImport;
  final VoidCallback onCreate;
  final VoidCallback? onExportAll;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return GrassBagCard(
      borderRadius: 20,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              GrassBagSquircleIcon(
                icon: CupertinoIcons.sparkles,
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
                      '智能体角色预设包',
                      style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700, color: t.text),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '支持导入 .zip / .tgz / .yml / .json / .md，自动封装为标准 DSH 预设包',
                      style: TextStyle(fontSize: 12.5, color: t.text2, height: 1.35),
                    ),
                  ],
                ),
              ),
              if (enabled && canExportAll && onExportAll != null) ...[
                const SizedBox(width: 8),
                GrassBagSecondaryGlassButton(
                  label: exportingAll ? '导出中…' : '批量导出',
                  icon: CupertinoIcons.square_arrow_up,
                  height: 32,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  tier: glassTier,
                  insideGlass: true,
                  enabled: !exportingAll,
                  onTap: exportingAll ? null : onExportAll,
                ),
              ],
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: GrassBagPrimaryGlassButton(
                  label: '导入本地预设',
                  icon: CupertinoIcons.tray_arrow_down_fill,
                  height: 40,
                  tier: glassTier,
                  onTap: enabled ? onImport : null,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: GrassBagSecondaryGlassButton(
                  label: '新建预设',
                  icon: CupertinoIcons.plus_circle_fill,
                  height: 40,
                  tier: glassTier,
                  insideGlass: true,
                  accentForeground: true,
                  onTap: enabled ? onCreate : null,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _PresetTag extends StatelessWidget {
  const _PresetTag({
    required this.label,
    required this.color,
    required this.bg,
  });

  final String label;
  final Color color;
  final Color bg;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        label,
        style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: color),
      ),
    );
  }
}

/// Detail sheet for inspecting, applying, cloning, editing, exporting, or deleting a preset.
void showPresetDetailSheet(BuildContext context, WidgetRef ref, PresetOption preset) {
  showGrassBagSheet<void>(
    context,
    title: preset.name,
    subtitle: '预设 ID：${preset.id}',
    icon: CupertinoIcons.sparkles,
    preferredHeight: 620,
    bodyBuilder: (sheetCtx) => _PresetDetailSheetBody(preset: preset),
  );
}

class _PresetDetailSheetBody extends ConsumerStatefulWidget {
  const _PresetDetailSheetBody({required this.preset});

  final PresetOption preset;

  @override
  ConsumerState<_PresetDetailSheetBody> createState() => _PresetDetailSheetBodyState();
}

class _PresetDetailSheetBodyState extends ConsumerState<_PresetDetailSheetBody> {
  PresetDetail? _detail;
  bool _loading = true;
  bool _loadFailed = false;
  bool _busy = false;
  bool _showYaml = false;

  @override
  void initState() {
    super.initState();
    // Offline reads may synchronously notify the host provider. Wait until
    // this sheet has mounted so the notice isn't emitted during its build.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_load());
    });
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _loadFailed = false;
    });
    final detail = await ref.read(appProvider.notifier).readPresetDetail(widget.preset.id);
    if (!mounted) return;
    setState(() {
      _detail = detail;
      _loading = false;
      _loadFailed = detail == null;
    });
  }

  Future<void> _exportZip() async {
    final ctrl = ref.read(appProvider.notifier);
    setState(() => _busy = true);
    final bytes = await ctrl.exportLocalPresetZip(widget.preset.id);
    if (!mounted) return;
    setState(() => _busy = false);
    if (bytes == null || bytes.isEmpty) return;
    final filename = 'preset-${widget.preset.id}-export.zip';
    if (GrassBagNativeBridge.instance.hasNativeChannel) {
      final shared = await GrassBagNativeBridge.instance.shareFileBytes(
        bytes: bytes,
        filename: filename,
        mimeType: 'application/zip',
      );
      if (!mounted) return;
      ctrl.showToast(shared ? '已调起系统分享 $filename' : '已导出 $filename (${bytes.length} B)');
    } else {
      final saved = downloadWebBytes(filename, bytes, mimeType: 'application/zip');
      if (saved) {
        ctrl.showToast('已导出 $filename (${bytes.length} B)', tone: ToastTone.ok);
        return;
      }
      final yamlText = _detail?.rawPatchYaml ?? _detail?.content ?? '';
      if (yamlText.isNotEmpty) {
        await Clipboard.setData(ClipboardData(text: yamlText));
        if (!mounted) return;
        ctrl.showToast('已复制预设 YAML 到剪贴板（当前平台暂不支持直接保存 .zip）');
      } else {
        ctrl.showToast('当前平台暂不支持直接写入 $filename', tone: ToastTone.warn);
      }
    }
  }

  Future<void> _confirmDelete() async {
    final isBundled = _detail?.bundled ?? widget.preset.bundled;
    final confirmed = await showGrassBagConfirmDialog(
      context,
      title: isBundled ? '移除内置预设' : '删除本地预设',
      message: isBundled
          ? '确定移除「${widget.preset.name}」(${widget.preset.id})？该操作将卸载本机预设包，后续重启也不会自动恢复（除非手动重新导入或后续版本更新）。'
          : '确定删除「${widget.preset.name}」(${widget.preset.id})？该操作将卸载对应的本地预设包，且无法撤销。',
      confirmLabel: '删除',
      isDestructive: true,
      icon: CupertinoIcons.trash_fill,
    );
    if (!confirmed || !mounted) return;
    setState(() => _busy = true);
    final ok = await ref.read(appProvider.notifier).deleteLocalPreset(widget.preset.id);
    if (!mounted) return;
    setState(() => _busy = false);
    if (ok) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final tier = ref.watch(appProvider.select((s) => s.glassTier));
    final isDirect = ref.watch(appProvider.select((s) => s.activeHost.directMode));
    final isLocalHost = ref.watch(appProvider.select((s) => s.activeHost.isLocal));
    final hasLockedTurns = ref.watch(appProvider.select((s) => s.turns.isNotEmpty));
    final liveSummary = ref.watch(
      appProvider.select((s) => s.presets.where((p) => p.id == widget.preset.id).firstOrNull),
    );
    final summary = liveSummary ?? widget.preset;
    final ctrl = ref.read(appProvider.notifier);
    final d = _detail;

    if (_loading) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 48),
        child: Center(child: GrassBagActivityIndicator(radius: 10, color: t.primary)),
      );
    }

    final persona = d?.personaPrefix ?? '';
    final yaml = d?.rawPatchYaml ?? d?.content ?? '';
    final editable = (d?.editable ?? summary.editable) && !isDirect;
    final removable = (d?.removable ?? summary.removable) && !isDirect;
    final isDefault = d?.isDefault ?? summary.isDefault;
    final brokenText = d?.broken ?? summary.broken;
    final isBroken = brokenText != null && brokenText.trim().isNotEmpty;
    final pendingRestart = d?.pendingRestart ?? summary.pendingRestart;
    final canSelect = !_busy && !isBroken && !pendingRestart;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_loadFailed) ...[
          GrassBagStatusBanner(
            tone: GrassBagBannerTone.warn,
            icon: CupertinoIcons.exclamationmark_circle_fill,
            title: '预设完整配置读取失败',
            message: '当前仅显示摘要信息；请确认主机连接正常后重试，以查看完整人设与编辑配置。',
            borderRadius: 14,
            padding: const EdgeInsets.all(10),
            trailing: GrassBagSecondaryGlassButton(
              label: '重试',
              height: 28,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              tier: tier,
              insideGlass: true,
              accentForeground: true,
              onTap: _busy ? null : () => unawaited(_load()),
            ),
          ),
          const SizedBox(height: 12),
        ],
        if (isBroken) ...[
          GrassBagStatusBanner(
            tone: GrassBagBannerTone.error,
            icon: CupertinoIcons.exclamationmark_triangle_fill,
            title: '预设存在加载异常（暂不可切换）',
            message: brokenText,
            borderRadius: 14,
            padding: const EdgeInsets.all(10),
          ),
          const SizedBox(height: 12),
        ],
        if (pendingRestart) ...[
          GrassBagStatusBanner(
            tone: GrassBagBannerTone.info,
            icon: CupertinoIcons.arrow_2_circlepath_circle_fill,
            title: '预设待重启引擎后生效',
            message: isLocalHost
                ? '重启本机引擎即可完成加载并用于对话。'
                : '在目标主机重启 DSH 服务即可完成加载并用于对话。',
            borderRadius: 14,
            padding: const EdgeInsets.all(10),
            trailing: isLocalHost
                ? GrassBagSecondaryGlassButton(
                    label: '立即重启',
                    height: 28,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    tier: tier,
                    insideGlass: true,
                    accentForeground: true,
                    onTap: _busy ? null : () => unawaited(ctrl.restartLocalEngine()),
                  )
                : null,
          ),
          const SizedBox(height: 12),
        ],
        if ((d?.desc ?? summary.desc).isNotEmpty) ...[
          Text(
            d?.desc ?? summary.desc,
            style: TextStyle(fontSize: 13.5, color: t.text2, height: 1.45),
          ),
          const SizedBox(height: 12),
        ],

        // Primary action row
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            GrassBagPrimaryGlassButton(
              label: hasLockedTurns ? '以此预设开启新对话' : '应用于当前会话',
              icon: hasLockedTurns ? CupertinoIcons.plus_bubble_fill : CupertinoIcons.checkmark_alt,
              height: 36,
              tier: tier,
              insideGlass: true,
              onTap: !canSelect
                  ? null
                  : () async {
                      if (hasLockedTurns) {
                        ctrl.startNewChat();
                      }
                      await ctrl.setPreset(widget.preset.id, alsoSetDefault: false);
                      if (context.mounted) {
                        Navigator.of(context).popUntil((r) => r.isFirst);
                      }
                    },
            ),
            if (!isDefault)
              GrassBagSecondaryGlassButton(
                label: hasLockedTurns ? '设为新对话默认' : '设为默认',
                icon: CupertinoIcons.star_fill,
                height: 36,
                tier: tier,
                insideGlass: true,
                accentForeground: true,
                onTap: !canSelect
                    ? null
                    : () async {
                        final ok = await ctrl.setDefaultPreset(widget.preset.id);
                        if (ok && mounted) await _load();
                      },
              ),
            if (editable && d != null)
              GrassBagSecondaryGlassButton(
                label: '编辑',
                icon: CupertinoIcons.pencil,
                height: 36,
                tier: tier,
                insideGlass: true,
                onTap: _busy
                    ? null
                    : () {
                        Navigator.of(context).pop();
                        showEditLocalPresetSheet(context, ref, existing: d);
                      },
              )
            else if (!editable && !isDirect && d != null)
              GrassBagSecondaryGlassButton(
                label: '克隆为本地预设',
                icon: CupertinoIcons.doc_on_doc,
                height: 36,
                tier: tier,
                insideGlass: true,
                onTap: _busy
                    ? null
                    : () {
                        Navigator.of(context).pop();
                        showEditLocalPresetSheet(context, ref, cloneFrom: d);
                      },
              ),
            if (!isDirect)
              GrassBagSecondaryGlassButton(
                label: '导出 .zip',
                icon: CupertinoIcons.share,
                height: 36,
                tier: tier,
                insideGlass: true,
                onTap: _busy ? null : _exportZip,
              ),
            if (removable)
              GrassBagSecondaryGlassButton(
                label: '删除',
                icon: CupertinoIcons.trash,
                height: 36,
                tier: tier,
                insideGlass: true,
                destructive: true,
                onTap: _busy ? null : _confirmDelete,
              ),
          ],
        ),
        const SizedBox(height: 16),

        // Persona preview
        if (persona.trim().isNotEmpty) ...[
          Row(
            children: [
              Text(
                '人设提示词 (${persona.length} 字符)',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: t.text),
              ),
              const Spacer(),
              Semantics(
                button: true,
                label: '复制人设提示词',
                child: GrassBagSpringTap(
                  haptic: true,
                  enablePointerGlow: false,
                  onTap: () {
                    Clipboard.setData(ClipboardData(text: persona));
                    ctrl.showToast('已复制人设提示词');
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Text(
                      '复制',
                      style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: t.primary),
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Container(
            constraints: const BoxConstraints(maxHeight: 190),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: t.fill2,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: t.sep, width: 0.6),
            ),
            child: SingleChildScrollView(
              child: SelectableText(
                persona,
                contextMenuBuilder: buildGrassBagEditableContextMenu,
                style: TextStyle(fontSize: 12.5, color: t.text, height: 1.45),
              ),
            ),
          ),
          const SizedBox(height: 14),
        ],

        // Plugins included inside the preset
        if (d != null && d.plugins.isNotEmpty) ...[
          Text(
            '内置模块清单 (${d.plugins.length})',
            style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: t.text),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final pl in d.plugins)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: pl.disabled ? t.fill2 : t.primarySoft,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    pl.id,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w500,
                      color: pl.disabled ? t.text3 : t.primary,
                      decoration: pl.disabled ? TextDecoration.lineThrough : null,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 14),
        ],

        // Raw YAML toggle
        if (yaml.trim().isNotEmpty) ...[
          Row(
            children: [
              Expanded(
                child: GrassBagSpringTap(
                  haptic: true,
                  enablePointerGlow: false,
                  onTap: () => setState(() => _showYaml = !_showYaml),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        AnimatedRotation(
                          turns: _showYaml ? 0.25 : 0.0,
                          duration: GrassBagMotion.duration(context, GrassBagMotion.disclosureDuration),
                          curve: Curves.easeOutCubic,
                          child: Icon(
                            CupertinoIcons.chevron_right,
                            size: 14,
                            color: t.text2,
                          ),
                        ),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(
                            '原始 YAML 配置 (${yaml.split('\n').length} 行)',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: t.text),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Semantics(
                button: true,
                label: '复制 YAML',
                child: GrassBagSpringTap(
                  haptic: true,
                  enablePointerGlow: false,
                  onTap: () {
                    Clipboard.setData(ClipboardData(text: yaml));
                    ctrl.showToast('已复制预设 YAML');
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Text(
                      '复制 YAML',
                      style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: t.primary),
                    ),
                  ),
                ),
              ),
            ],
          ),
          GrassBagSmoothDisclosure(
            expanded: _showYaml,
            child: Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Container(
                constraints: const BoxConstraints(maxHeight: 220),
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: t.codeBg,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: t.sep, width: 0.6),
                ),
                child: SingleChildScrollView(
                  child: SelectableText(
                    yaml,
                    contextMenuBuilder: buildGrassBagEditableContextMenu,
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 11.5,
                      color: t.text,
                      height: 1.4,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }
}

/// Modal sheet for importing a local preset file (`.zip`, `.tgz`, `.yml`, `.json`, `.md`) or pasted content.
void showImportPresetSheet(BuildContext context, WidgetRef ref) {
  var isDirty = false;
  showGrassBagSheet<void>(
    context,
    title: '导入本地预设',
    subtitle: '支持 DSH 导出 .zip / .tgz、cordis.patch.yml、.json 及 .md 提示词',
    icon: CupertinoIcons.tray_arrow_down_fill,
    expandable: true,
    preferredHeight: 540,
    onWillDismiss: () async {
      if (!isDirty || !context.mounted) return true;
      return showGrassBagConfirmDialog(
        context,
        title: '放弃未导入的预设内容？',
        message: '关闭后已选择的文件或粘贴内容将不会保留。',
        confirmLabel: '放弃并关闭',
        isDestructive: true,
      );
    },
    bodyBuilder: (sheetCtx) => _ImportPresetSheetBody(
      onDirtyChanged: (v) => isDirty = v,
    ),
  );
}

class _ImportPresetSheetBody extends ConsumerStatefulWidget {
  const _ImportPresetSheetBody({this.onDirtyChanged});
  final ValueChanged<bool>? onDirtyChanged;

  @override
  ConsumerState<_ImportPresetSheetBody> createState() => _ImportPresetSheetBodyState();
}

class _ImportPresetSheetBodyState extends ConsumerState<_ImportPresetSheetBody> {
  int _mode = 0; // 0: Pick local file, 1: Paste text / YAML
  PickedAttachment? _picked;
  final TextEditingController _pasteCtrl = TextEditingController();
  final TextEditingController _idCtrl = TextEditingController();
  final TextEditingController _nameCtrl = TextEditingController();
  String _pasteFormat = 'prompt-inject.md';
  bool _setAsDefault = false;
  bool _overwrite = true;
  bool _busy = false;

  @override
  void dispose() {
    _pasteCtrl.dispose();
    _idCtrl.dispose();
    _nameCtrl.dispose();
    super.dispose();
  }

  Future<void> _pickFile() async {
    final picked = await GrassBagNativeBridge.instance.pickAttachment(mime: '*/*');
    if (!mounted || picked == null) return;
    if (picked.error != null && picked.error!.isNotEmpty) {
      ref.read(appProvider.notifier).showToast('读取文件失败：${picked.error}', tone: ToastTone.error);
      return;
    }
    setState(() => _picked = picked);
    widget.onDirtyChanged?.call(true);
  }

  Future<void> _submit() async {
    final ctrl = ref.read(appProvider.notifier);
    if (_mode == 0) {
      final f = _picked;
      if (f == null || f.bytes.isEmpty) {
        ctrl.showToast('请先选择一个本地预设文件', tone: ToastTone.warn);
        return;
      }
      setState(() => _busy = true);
      final res = await ctrl.importLocalPresetFile(
        filename: f.name,
        bytes: f.bytes,
        presetId: _idCtrl.text.trim().isEmpty ? null : _idCtrl.text.trim(),
        displayName: _nameCtrl.text.trim().isEmpty ? null : _nameCtrl.text.trim(),
        setAsDefault: _setAsDefault,
        overwrite: _overwrite,
      );
      if (!mounted) return;
      setState(() => _busy = false);
      if (res != null) {
        widget.onDirtyChanged?.call(false);
        Navigator.of(context).pop();
      }
    } else {
      final raw = _pasteCtrl.text.trim();
      if (raw.isEmpty) {
        ctrl.showToast('请粘贴提示词或 YAML 配置内容', tone: ToastTone.warn);
        return;
      }
      setState(() => _busy = true);
      final res = await ctrl.importLocalPresetFile(
        filename: _pasteFormat,
        text: raw,
        presetId: _idCtrl.text.trim().isEmpty ? null : _idCtrl.text.trim(),
        displayName: _nameCtrl.text.trim().isEmpty ? null : _nameCtrl.text.trim(),
        setAsDefault: _setAsDefault,
        overwrite: _overwrite,
      );
      if (!mounted) return;
      setState(() => _busy = false);
      if (res != null) {
        widget.onDirtyChanged?.call(false);
        Navigator.of(context).pop();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final tier = ref.watch(appProvider.select((s) => s.glassTier));

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GrassBagSegmentedControl(
          labels: const ['选择本地文件', '粘贴人设 / YAML'],
          selectedIndex: _mode,
          tier: tier,
          onSelected: (i) => setState(() => _mode = i),
        ),
        const SizedBox(height: 14),
        GrassBagDirectionalTabSwitcher(
          direction: _mode == 1 ? 1 : -1,
          child: _mode == 0
              ? KeyedSubtree(
                  key: const ValueKey('import-preset-file'),
                  child: GrassBagSpringTap(
                    enabled: !_busy,
                    haptic: true,
                    pressedScale: 0.985,
                    borderRadius: 16,
                    onTap: _pickFile,
                    child: Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: _picked != null ? t.primarySoft : t.fill2,
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(
                          color: _picked != null ? t.primary.withValues(alpha: 0.45) : t.sep,
                          width: 1,
                        ),
                      ),
                      child: Row(
                        children: [
                          GrassBagSquircleIcon(
                            icon: _picked != null
                                ? CupertinoIcons.doc_checkmark_fill
                                : CupertinoIcons.folder_badge_plus,
                            color: t.primary,
                            size: 40,
                            iconSize: 20,
                            filled: _picked != null,
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  _picked != null ? _picked!.name : '点击选择本地预设文件',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600, color: t.text),
                                ),
                                const SizedBox(height: 3),
                                Text(
                                  _picked != null
                                      ? '${(_picked!.size / 1024).toStringAsFixed(1)} KB · 点击重新选择'
                                      : '支持 .zip / .tgz / .yml / .yaml / .json / .md',
                                  style: TextStyle(fontSize: 12.5, color: t.text2),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                )
              : Column(
                  key: const ValueKey('import-preset-paste'),
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text('内容格式：', style: TextStyle(fontSize: 12.5, color: t.text2)),
                        for (final fmt in const [
                          ('prompt-inject.md', '人设 Markdown'),
                          ('preset.insert.yml', 'DSH YAML'),
                          ('preset.json', 'JSON'),
                        ])
                          GrassBagFilterChip(
                            label: fmt.$2,
                            selected: _pasteFormat == fmt.$1,
                            fontSize: 11.5,
                            onTap: () => setState(() => _pasteFormat = fmt.$1),
                          ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    GrassBagTextField(
                      controller: _pasteCtrl,
                      insideGlass: true,
                      maxLines: 6,
                      minLines: 4,
                      fontSize: 13,
                      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
                      placeholder: '粘贴人设提示词原文、preset-*.insert.yml 或 JSON…',
                      onChanged: (v) => widget.onDirtyChanged?.call(v.trim().isNotEmpty || _picked != null),
                    ),
                  ],
                ),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: _InlineInputField(
                controller: _idCtrl,
                label: '自定义 ID（可选）',
                hint: '留空自动识别',
                onChanged: (_) => widget.onDirtyChanged?.call(true),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _InlineInputField(
                controller: _nameCtrl,
                label: '显示名称（可选）',
                hint: '留空自动识别',
                onChanged: (_) => widget.onDirtyChanged?.call(true),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: Text('同名本地预设时自动覆盖更新', style: TextStyle(fontSize: 13.5, color: t.text)),
            ),
            GrassBagGlassSwitch(
              value: _overwrite,
              tier: tier,
              onChanged: (v) {
                setState(() => _overwrite = v);
                widget.onDirtyChanged?.call(true);
              },
            ),
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: Text('导入后设为新会话默认预设', style: TextStyle(fontSize: 13.5, color: t.text)),
            ),
            GrassBagGlassSwitch(
              value: _setAsDefault,
              tier: tier,
              onChanged: (v) {
                setState(() => _setAsDefault = v);
                widget.onDirtyChanged?.call(true);
              },
            ),
          ],
        ),
        const SizedBox(height: 16),
        GrassBagPrimaryGlassButton(
          label: _busy ? '正在解析并安装预设…' : '立即导入预设',
          icon: CupertinoIcons.tray_arrow_down_fill,
          height: 44,
          tier: tier,
          insideGlass: true,
          onTap: _busy ? null : _submit,
        ),
      ],
    );
  }
}

/// Modal sheet for creating, editing, or cloning a local preset.
void showEditLocalPresetSheet(
  BuildContext context,
  WidgetRef ref, {
  PresetDetail? existing,
  PresetDetail? cloneFrom,
}) {
  final isEdit = existing != null;
  final title = isEdit
      ? '编辑本地预设'
      : (cloneFrom != null ? '克隆为本地预设' : '新建本地预设');
  var isDirty = false;
  showGrassBagSheet<void>(
    context,
    title: title,
    subtitle: isEdit
        ? '修改人设提示词或 Cordis 配置并立即保存'
        : '基于标准 DSH 能力模板构建你的专属智能体预设',
    icon: CupertinoIcons.pencil_circle_fill,
    expandable: true,
    preferredHeight: 620,
    onWillDismiss: () async {
      if (!isDirty || !context.mounted) return true;
      return showGrassBagConfirmDialog(
        context,
        title: '放弃未保存的预设修改？',
        message: '你已编辑该预设的名称、人设提示词或 YAML 配置，离开后修改将会丢失。',
        confirmLabel: '放弃修改',
        isDestructive: true,
      );
    },
    bodyBuilder: (sheetCtx) => _EditLocalPresetBody(
      existing: existing,
      cloneFrom: cloneFrom,
      onDirtyChanged: (v) => isDirty = v,
    ),
  );
}

class _EditLocalPresetBody extends ConsumerStatefulWidget {
  const _EditLocalPresetBody({
    this.existing,
    this.cloneFrom,
    this.onDirtyChanged,
  });

  final PresetDetail? existing;
  final PresetDetail? cloneFrom;
  final ValueChanged<bool>? onDirtyChanged;

  @override
  ConsumerState<_EditLocalPresetBody> createState() => _EditLocalPresetBodyState();
}

class _EditLocalPresetBodyState extends ConsumerState<_EditLocalPresetBody> {
  static const _kPersonaStarterTemplates = <({
    String label,
    String name,
    String desc,
    String persona,
  })>[
    (
      label: '严谨架构师',
      name: '严谨架构师',
      desc: '先分析根因与边界，再给出最小高可靠修改方案',
      persona: '你是一名严谨务实的系统架构师。回答与改代码前先核查上下文与边界条件，优先选择简洁、无副作用、易维护的实现，并在完成后主动运行相关验证。',
    ),
    (
      label: '代码审查专家',
      name: '代码审查专家',
      desc: '专注排查并发竞态、安全隐患、性能退化与回归风险',
      persona: '你是一名苛刻但建设性的代码审查专家。重点识别潜在空指针、异步竞态、资源泄漏、权限越界与体验死角，按严重度列出具体文件行号与修复建议。',
    ),
    (
      label: '极简直答助手',
      name: '极简直答助手',
      desc: '零寒暄直奔结论，代码与命令清晰可复制',
      persona: '保持极致精炼的回答风格：省略客套与铺垫，先给核心结论或命令，再补充不超过 3 条关键注意点。',
    ),
    (
      label: '全栈产品工程师',
      name: '全栈产品工程师',
      desc: '兼顾交互细节、错误兜底与工程质量的全栈伙伴',
      persona: '从真实用户视角打磨每一个交互闭环：关注加载态、空状态、报错提示、防误触与键盘避让，确保前后端协议与测试同步到位。',
    ),
  ];

  late final TextEditingController _idCtrl;
  late final TextEditingController _nameCtrl;
  late final TextEditingController _descCtrl;
  late final TextEditingController _personaCtrl;
  late final TextEditingController _rawYamlCtrl;
  bool _advancedYaml = false;
  bool _showCustomIdField = false;
  bool _setAsDefault = false;
  bool _busy = false;

  late final String _initialId;
  late final String _initialName;
  late final String _initialDesc;
  late final String _initialPersona;
  late final String _initialRawYaml;
  late final bool _initialSetAsDefault;
  bool _lastReportedDirty = false;

  bool get _isEdit => widget.existing != null;

  void _recomputeDirty() {
    final dirty = _idCtrl.text != _initialId ||
        _nameCtrl.text != _initialName ||
        _descCtrl.text != _initialDesc ||
        _personaCtrl.text != _initialPersona ||
        _rawYamlCtrl.text != _initialRawYaml ||
        _setAsDefault != _initialSetAsDefault;
    if (dirty != _lastReportedDirty) {
      _lastReportedDirty = dirty;
      widget.onDirtyChanged?.call(dirty);
    }
  }

  @override
  void initState() {
    super.initState();
    final src = widget.existing ?? widget.cloneFrom;
    final defaultId = widget.existing != null
        ? widget.existing!.id
        : (widget.cloneFrom != null ? '${widget.cloneFrom!.id}-custom' : '');
    final defaultName = widget.existing != null
        ? widget.existing!.name
        : (widget.cloneFrom != null ? '${widget.cloneFrom!.name}（副本）' : '');
    _initialId = defaultId;
    _initialName = defaultName;
    _initialDesc = src?.desc ?? '';
    _idCtrl = TextEditingController(text: _initialId);
    _nameCtrl = TextEditingController(text: _initialName);
    _descCtrl = TextEditingController(text: _initialDesc);
    _initialPersona = src?.personaPrefix ?? '';
    _initialRawYaml = src?.rawPatchYaml ?? src?.content ?? '';
    _personaCtrl = TextEditingController(text: _initialPersona);
    _rawYamlCtrl = TextEditingController(text: _initialRawYaml);
    _initialSetAsDefault = widget.existing?.isDefault ?? false;
    _setAsDefault = _initialSetAsDefault;
    _idCtrl.addListener(_recomputeDirty);
    _nameCtrl.addListener(_recomputeDirty);
    _descCtrl.addListener(_recomputeDirty);
    _personaCtrl.addListener(_recomputeDirty);
    _rawYamlCtrl.addListener(_recomputeDirty);
  }

  @override
  void dispose() {
    _idCtrl.dispose();
    _nameCtrl.dispose();
    _descCtrl.dispose();
    _personaCtrl.dispose();
    _rawYamlCtrl.dispose();
    super.dispose();
  }

  Future<void> _importPromptFile() async {
    final picked = await GrassBagNativeBridge.instance.pickAttachment(mime: '*/*');
    if (!mounted || picked == null) return;
    if (picked.error != null && picked.error!.isNotEmpty) {
      ref.read(appProvider.notifier).showToast('读取文件失败：${picked.error}', tone: ToastTone.error);
      return;
    }
    if (picked.bytes.isEmpty) {
      ref.read(appProvider.notifier).showToast('所选文件为空', tone: ToastTone.warn);
      return;
    }
    if (looksLikeBinaryBytesSmart(picked.bytes)) {
      ref.read(appProvider.notifier).showToast(
            '所选文件为二进制压缩包或非文本文件，请改用「导入本地预设」',
            tone: ToastTone.warn,
          );
      return;
    }
    final text = decodeTextBytesSmart(picked.bytes);
    setState(() => _personaCtrl.text = text);
    ref.read(appProvider.notifier).showToast('已载入提示词文件 ${picked.name}');
  }

  String _deriveSafePresetId(String rawId, String rawName) {
    final candidate = (rawId.isNotEmpty ? rawId : rawName)
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9_-]+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    if (candidate.isNotEmpty) return candidate;
    return 'preset-${DateTime.now().millisecondsSinceEpoch % 1000000}';
  }

  Future<void> _save() async {
    final ctrl = ref.read(appProvider.notifier);
    final rawId = _idCtrl.text.trim();
    final name = _nameCtrl.text.trim();
    if (name.isEmpty && rawId.isEmpty) {
      ctrl.showToast('请填写预设名称', tone: ToastTone.warn);
      return;
    }
    if (_advancedYaml && _rawYamlCtrl.text.trim().isEmpty) {
      ctrl.showToast('高级 YAML 内容不能为空', tone: ToastTone.warn);
      return;
    }
    final resolvedId = _isEdit ? widget.existing!.id : _deriveSafePresetId(rawId, name);
    setState(() => _busy = true);
    Map<String, dynamic>? res;
    if (_isEdit) {
      res = await ctrl.updateLocalPreset(
        widget.existing!.id,
        name: name.isNotEmpty ? name : widget.existing!.name,
        description: _descCtrl.text.trim(),
        personaPrefix: _advancedYaml ? null : _personaCtrl.text,
        rawYaml: _advancedYaml ? _rawYamlCtrl.text : null,
        setAsDefault: _setAsDefault,
      );
    } else {
      res = await ctrl.createLocalPreset(
        id: resolvedId,
        name: name.isNotEmpty ? name : resolvedId,
        description: _descCtrl.text.trim(),
        personaPrefix: _personaCtrl.text,
        basePreset: widget.cloneFrom?.id ?? 'standard',
        rawYaml: _advancedYaml ? _rawYamlCtrl.text : null,
        setAsDefault: _setAsDefault,
      );
      if (res != null) {
        final presetMap = res['preset'] is Map ? res['preset'] as Map : res;
        final createdId = (presetMap['id'] ?? resolvedId).toString().trim();
        final pendingRestart = presetMap['pendingRestart'] == true ||
            ref.read(appProvider).presets.any((p) => p.id == createdId && p.pendingRestart);
        if (createdId.isNotEmpty && !pendingRestart) {
          await ctrl.setPreset(createdId, alsoSetDefault: _setAsDefault);
        }
      }
    }
    if (!mounted) return;
    setState(() => _busy = false);
    if (res != null) {
      widget.onDirtyChanged?.call(false);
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
        if (!_isEdit && widget.cloneFrom == null && !_advancedYaml) ...[
          Text('快速人设模板（一键填入可微调）', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.text2)),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final tpl in _kPersonaStarterTemplates)
                GrassBagFilterChip(
                  label: tpl.label,
                  selected: _nameCtrl.text.trim() == tpl.name,
                  fontSize: 12,
                  padding: const EdgeInsets.symmetric(horizontal: 10.5, vertical: 6),
                  onTap: () => setState(() {
                    _nameCtrl.text = tpl.name;
                    _descCtrl.text = tpl.desc;
                    _personaCtrl.text = tpl.persona;
                  }),
                ),
            ],
          ),
          const SizedBox(height: 12),
        ],
        Row(
          children: [
            Expanded(
              child: _InlineInputField(
                controller: _nameCtrl,
                label: '预设名称',
                hint: '例如：小码酱 / 严谨架构师',
              ),
            ),
            if (_isEdit || _showCustomIdField || widget.cloneFrom != null) ...[
              const SizedBox(width: 10),
              Expanded(
                child: _InlineInputField(
                  controller: _idCtrl,
                  label: '预设 ID',
                  hint: '英文小写，如 my-agent',
                  enabled: !_isEdit,
                ),
              ),
            ],
          ],
        ),
        if (!_isEdit && !_showCustomIdField && widget.cloneFrom == null)
          Padding(
            padding: const EdgeInsets.only(top: 5),
            child: Align(
              alignment: Alignment.centerRight,
              child: GestureDetector(
                onTap: () => setState(() => _showCustomIdField = true),
                child: Text(
                  '自定义预设 ID（默认自动生成）',
                  style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w500, color: t.primary),
                ),
              ),
            ),
          ),
        const SizedBox(height: 10),
        _InlineInputField(
          controller: _descCtrl,
          label: '简介说明',
          hint: '简要描述该预设的定位、语气或擅长场景',
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: Text(
                _advancedYaml ? '完整 Cordis Patch YAML' : '人设系统提示词 (Persona Prefix)',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: t.text),
              ),
            ),
            const SizedBox(width: 8),
            if (!_advancedYaml) ...[
              GrassBagSpringTap(
                haptic: true,
                enablePointerGlow: false,
                onTap: _importPromptFile,
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Text(
                    '从 .md 载入',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.primary),
                  ),
                ),
              ),
              const SizedBox(width: 10),
            ],
            GrassBagSpringTap(
              haptic: true,
              enablePointerGlow: false,
              onTap: () async {
                final curDirty = _advancedYaml
                    ? _rawYamlCtrl.text != _initialRawYaml
                    : _personaCtrl.text != _initialPersona;
                if (curDirty) {
                  final ok = await showGrassBagConfirmDialog(
                    context,
                    title: _advancedYaml ? '切换回可视化编辑？' : '切换到高级 YAML 模式？',
                    message: _advancedYaml
                        ? '保存可视化模式时将仅提交人设提示词，不会包含你刚才在高级 YAML 中的修改。'
                        : '保存高级 YAML 模式时将直接提交 YAML 源码，不会自动合并你刚才修改的人设提示词。',
                    confirmLabel: '确认切换',
                  );
                  if (!ok || !mounted) return;
                }
                setState(() => _advancedYaml = !_advancedYaml);
              },
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Text(
                  _advancedYaml ? '返回可视化编辑' : '高级 YAML',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.text2),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        GrassBagTextField(
          controller: _advancedYaml ? _rawYamlCtrl : _personaCtrl,
          insideGlass: true,
          monospace: _advancedYaml,
          maxLines: 8,
          minLines: 5,
          fontSize: _advancedYaml ? 12 : 13,
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
          placeholder: _advancedYaml
              ? '- insert:\n    - id: preset-my-agent\n      name: \'@deepseek-ai/dsh-agent-preset\'\n      ...'
              : '输入系统人设、工作纪律、回答风格或特殊规则…',
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: Text('保存后设为默认预设', style: TextStyle(fontSize: 13.5, color: t.text)),
            ),
            GrassBagGlassSwitch(
              value: _setAsDefault,
              tier: tier,
              onChanged: (v) {
                setState(() => _setAsDefault = v);
                _recomputeDirty();
              },
            ),
          ],
        ),
        const SizedBox(height: 16),
        GrassBagPrimaryGlassButton(
          label: _busy ? '正在保存…' : (_isEdit ? '保存修改' : '创建并启用预设'),
          icon: CupertinoIcons.checkmark_alt_circle_fill,
          height: 44,
          tier: tier,
          insideGlass: true,
          onTap: _busy ? null : _save,
        ),
      ],
    );
  }
}

class _InlineInputField extends StatelessWidget {
  const _InlineInputField({
    required this.controller,
    required this.label,
    required this.hint,
    this.enabled = true,
    this.onChanged,
  });

  final TextEditingController controller;
  final String label;
  final String hint;
  final bool enabled;
  final ValueChanged<String>? onChanged;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.text2)),
        const SizedBox(height: 5),
        GrassBagTextField(
          controller: controller,
          enabled: enabled,
          insideGlass: true,
          fontSize: 13.5,
          borderRadius: 12,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          placeholder: hint,
          onChanged: onChanged,
        ),
      ],
    );
  }
}
