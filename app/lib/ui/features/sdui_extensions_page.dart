import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/ui_adapter.dart';
import '../common/grassbag_sheets.dart';
import '../sdui/sdui_renderer.dart';
import '../sdui/sdui_surface.dart';
import 'host_capability_details.dart';

class SduiExtensionsPage extends ConsumerStatefulWidget {
  const SduiExtensionsPage({super.key, this.initialViewId});

  final String? initialViewId;

  @override
  ConsumerState<SduiExtensionsPage> createState() => _SduiExtensionsPageState();
}

class _SduiExtensionsPageState extends ConsumerState<SduiExtensionsPage> {
  String _activeViewId = 'host-diagnostics';
  int _tabDirection = 0;
  bool _loading = false;
  int _loadSeq = 0;

  @override
  void initState() {
    super.initState();
    final surfaces = ref.read(appProvider).sduiSurfaces;
    if (widget.initialViewId != null && widget.initialViewId!.isNotEmpty) {
      _activeViewId = widget.initialViewId!;
    } else if (surfaces.isNotEmpty) {
      _activeViewId = surfaces.first.id;
    }
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _loadCurrent(refreshSurfaces: surfaces.isEmpty),
    );
  }

  Future<void> _loadCurrent({bool refreshSurfaces = false, bool silent = true}) async {
    if (!mounted) return;
    final seq = ++_loadSeq;
    setState(() => _loading = true);
    try {
      if (refreshSurfaces) {
        await ref.read(appProvider.notifier).refreshSduiSurfaces(silent: silent);
      }
      if (!mounted || seq != _loadSeq) return;
      final surfaces = ref.read(appProvider).sduiSurfaces;
      if (surfaces.isNotEmpty && !surfaces.any((s) => s.id == _activeViewId)) {
        setState(() => _activeViewId = surfaces.first.id);
      }
      if (_activeViewId.isNotEmpty) {
        await ref.read(appProvider.notifier).loadSduiView(_activeViewId);
      }
    } finally {
      if (mounted && seq == _loadSeq) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<String>(appProvider.select((s) => s.activeHostId), (prev, next) {
      if (prev != null && prev != next && mounted) {
        _loadCurrent(refreshSurfaces: true);
      }
    });
    ref.listen<ConnectionPhase>(appProvider.select((s) => s.connectionPhase), (prev, next) {
      if (next == ConnectionPhase.connected && prev != ConnectionPhase.connected && mounted) {
        unawaited(_loadCurrent(refreshSurfaces: true));
      }
    });
    ref.watch(
      appProvider.select(
        (s) => (
          sduiSurfaces: s.sduiSurfaces,
          activeView: s.sduiViews[_activeViewId],
          activeHostName: s.activeHost.name,
          activeHostId: s.activeHostId,
          glassTier: s.glassTier,
          connectionPhase: s.connectionPhase,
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

    final surfaces = state.sduiSurfaces;
    final activeView = state.sduiViews[_activeViewId];
    final viewId = _activeViewId;
    void select(int index) {
      final meta = surfaces[index];
      if (_activeViewId == meta.id) return;
      final prevIdx = surfaces.indexWhere((s) => s.id == _activeViewId);
      setState(() {
        _tabDirection = prevIdx < 0 ? 0 : index.compareTo(prevIdx);
        _activeViewId = meta.id;
      });
      unawaited(_loadCurrent());
    }
    Future<String?> invoke(String actionId, Map<String,dynamic>? payload) async {
      if (!mounted || _activeViewId != viewId ||
          ref.read(appProvider).activeHostId != state.activeHostId) {
        return '面板已更改，请重试。';
      }
      final navigator = Navigator.of(context);
      final prevSid = ref.read(appProvider).activeSessionId;
      final err = await ctrl.invokeSduiAction(viewId, actionId, payload);
      if (context.mounted && ref.read(appProvider).activeHostId == state.activeHostId &&
          _activeViewId == viewId && ref.read(appProvider).activeSessionId != prevSid &&
          ModalRoute.of(context)?.isCurrent == true) {
        navigator.pop();
      }
      return err;
    }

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
                  child: SduiSurfaceViewport(
                    key: ValueKey((state.activeHostId, viewId)),
                    root: activeView?.root, connected: state.connectionPhase == ConnectionPhase.connected,
                    padding: EdgeInsets.fromLTRB(16, topPad + 76, 16, 40 + botPad),
                    tabs: [for (final s in surfaces) s.title],
                    selected: surfaces.indexWhere((s) => s.id == viewId),
                    select: select, loading: _loading, tier: state.glassTier,
                    onAction: invoke, onCopied: (val) => ctrl.showToast('已复制：$val', tone: ToastTone.info),
                    reconnect: () => unawaited(ctrl.probeAndRefreshHost(state.activeHostId)),
                    refresh: () => unawaited(_loadCurrent(refreshSurfaces: true)),
                    fallback: RefreshIndicator.adaptive(
                    edgeOffset: topPad + 74,
                    onRefresh: () => _loadCurrent(refreshSurfaces: true),
                    child: ListView(
                      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                      physics: const BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics()),
                      padding: EdgeInsets.fromLTRB(16, topPad + 76, 16, 40 + botPad),
                      children: [
                        if (state.connectionPhase != ConnectionPhase.connected) ...[
                          GrassBagStatusBanner(
                            tone: GrassBagBannerTone.warn,
                            icon: CupertinoIcons.wifi_exclamationmark,
                            title: '未连接到 DSH 主机',
                            message: '扩展诊断面板数据实时来源于已连接的 DSH 主机，恢复连接后自动加载。',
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
                        GrassBagSmoothDisclosure(
                          expanded: _loading && activeView != null,
                          child: (_loading && activeView != null)
                              ? Padding(
                                  padding: const EdgeInsets.only(bottom: 10),
                                  child: GrassBagProgressBar(
                                    height: 2.5,
                                    color: t.primary,
                                    trackColor: t.fill1,
                                  ),
                                )
                              : const SizedBox.shrink(),
                        ),
                      if (surfaces.isNotEmpty) ...[
                        SizedBox(
                          height: 46,
                          child: ListView.separated(
                            scrollDirection: Axis.horizontal,
                            clipBehavior: Clip.none,
                            physics: const BouncingScrollPhysics(),
                            itemCount: surfaces.length,
                            separatorBuilder: (_, __) => const SizedBox(width: 8),
                            itemBuilder: (_, i) {
                              final meta = surfaces[i];
                              final selected = meta.id == _activeViewId;
                              return Center(
                                child: GrassBagFilterChip(
                                  label: meta.title,
                                  selected: selected,
                                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7.5),
                                  fontSize: 13,
                                  onTap: () => select(i),
                                ),
                              );
                            },
                          ),
                        ),
                        const SizedBox(height: 14),
                      ],
                      GrassBagDirectionalTabSwitcher(
                        direction: _tabDirection,
                        duration: const Duration(milliseconds: 170),
                        child: KeyedSubtree(
                          key: ValueKey('sdui-$_activeViewId'),
                          child: AnimatedSwitcher(
                            duration: GrassBagMotion.duration(
                              context,
                              const Duration(milliseconds: 150),
                            ),
                            layoutBuilder: (currentChild, previousChildren) => Stack(
                              alignment: Alignment.topCenter,
                              children: [
                                for (final prev in previousChildren)
                                  Positioned(top: 0, left: 0, right: 0, child: prev),
                                if (currentChild != null) currentChild,
                              ],
                            ),
                            child: (_loading && activeView == null)
                                ? GrassBagCard(
                                    key: const ValueKey('sdui-loading'),
                                    padding: const EdgeInsets.symmetric(vertical: 36),
                                    child: Center(
                                      child: GrassBagActivityIndicator(color: t.primary),
                                    ),
                                  )
                                : (activeView != null
                                    ? SduiNodeRenderer(
                                        key: ValueKey('sdui-view-$_activeViewId'),
                                        node: activeView.root,
                                        tier: state.glassTier,
                                        onAction: invoke,
                                      onCopied: (val) => ctrl.showToast('已复制：$val', tone: ToastTone.info),
                                    )
                                  : GrassBagEmptyStateCard(
                                      icon: CupertinoIcons.square_grid_2x2,
                                      title: surfaces.isNotEmpty ? '加载该面板失败' : '暂无可用扩展面板',
                                      subtitle: surfaces.isNotEmpty
                                          ? '未能拉取当前扩展面板视图，请点击下方重新加载'
                                          : '当已连接的 DSH 主机注册扩展面板时会在此自动渲染',
                                      actionLabel: '重新加载',
                                      actionIcon: CupertinoIcons.refresh,
                                      tier: state.glassTier,
                                      onAction: () => _loadCurrent(refreshSurfaces: true, silent: false),
                                    )),
                          ),
                        ),
                      ),
                    ],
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
              child: GrassBagUnifiedHeader(
                title: '诊断与扩展',
                subtitle: activeView?.title ?? state.activeHost.name,
                tier: state.glassTier,
                scrollProgressListenable: scrollProgress,
                onBack: () => Navigator.of(context).pop(),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // An App-owned navigation control, not part of the host's
                    // SDUI tree. Older hosts do not identify panel provenance.
                    if (viewId == 'host-diagnostics') ...[
                      GrassBagGlassPillButton(
                        tier: state.glassTier,
                        useOwnLayer: false,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        onTap: () => unawaited(openHostCapabilityDetails(context, state.activeHostId)),
                        child: Text(
                          '能力详情',
                          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: t.text),
                          textScaler: MediaQuery.textScalerOf(context).clamp(maxScaleFactor: 1.2),
                          maxLines: 1,
                        ),
                      ),
                      const SizedBox(width: 8),
                    ],
                    GrassBagGlassCircleButton(
                      icon: CupertinoIcons.refresh,
                      tooltip: '刷新数据',
                      tier: state.glassTier,
                      useOwnLayer: false,
                      onTap: () => _loadCurrent(refreshSurfaces: true, silent: false),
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
}
