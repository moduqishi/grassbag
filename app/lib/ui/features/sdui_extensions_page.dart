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
                            title: '未连接主机',
                            message: '恢复连接后自动加载扩展面板。',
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
                          height: 44,
                          child: _SduiEdgeFadeMask(
                            child: ListView.separated(
                              scrollDirection: Axis.horizontal,
                              clipBehavior: Clip.none,
                              padding: const EdgeInsets.only(right: 18),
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
                                ? _SduiFramelessLoadingPill(
                                    key: const ValueKey('sdui-loading'),
                                    label: '正在加载扩展面板…',
                                    topSpacer: surfaces.isNotEmpty ? 96 : 168,
                                  )
                                : (activeView != null
                                    ? SduiNodeRenderer(
                                        key: ValueKey('sdui-view-$_activeViewId'),
                                        node: activeView.root,
                                        tier: state.glassTier,
                                        onAction: invoke,
                                      onCopied: (val) => ctrl.showToast('已复制：$val', tone: ToastTone.info),
                                    )
                                  : _SduiFramelessEmptyHero(
                                      key: const ValueKey('sdui-empty-hero'),
                                      icon: CupertinoIcons.square_grid_2x2,
                                      title: surfaces.isNotEmpty ? '加载面板失败' : '暂无扩展面板',
                                      subtitle: surfaces.isNotEmpty
                                          ? '请点击下方重新加载'
                                          : '主机注册扩展面板后会在此显示',
                                      actionLabel: '重新加载',
                                      actionIcon: CupertinoIcons.refresh,
                                      tier: state.glassTier,
                                      topSpacer: surfaces.isNotEmpty ? 92 : 148,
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
      ),
    );
  }
}

/// Pure alpha [ShaderMask] fading horizontal scroll overflow at the trailing edge.
class _SduiEdgeFadeMask extends StatelessWidget {
  const _SduiEdgeFadeMask({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return ShaderMask(
      blendMode: BlendMode.dstIn,
      shaderCallback: (bounds) => const LinearGradient(
        begin: Alignment.centerLeft,
        end: Alignment.centerRight,
        colors: [Colors.white, Colors.white, Colors.transparent],
        stops: [0.0, 0.88, 1.0],
      ).createShader(bounds),
      child: child,
    );
  }
}

/// Frameless floating neutral frosted loading capsule positioned directly on
/// the atmospheric canvas with zero boxy wrapper card.
class _SduiFramelessLoadingPill extends StatelessWidget {
  const _SduiFramelessLoadingPill({
    super.key,
    required this.label,
    required this.topSpacer,
  });

  final String label;
  final double topSpacer;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final isLiquid = ambientTier == GrassBagGlassTier.liquid;
    final fill = isSolid
        ? t.cardSolid
        : (t.isDark
            ? Color.lerp(t.cardSolid, Colors.white, 0.05)!
                .withValues(alpha: isLiquid ? 0.58 : 0.74)
            : Colors.white.withValues(alpha: isLiquid ? 0.68 : 0.84));

    return Semantics(
      label: label,
      liveRegion: true,
      child: Padding(
        padding: EdgeInsets.only(top: topSpacer, bottom: 32),
        child: Center(
          child: GrassBagFresnelGlassSurface(
            isPill: true,
            elevated: false,
            paintTopSheen: false,
            tintColor: fill,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                GrassBagActivityIndicator(radius: 8, color: t.primary),
                const SizedBox(width: 10),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w500,
                    letterSpacing: -0.15,
                    color: t.text2,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Frameless Apple iOS 27 floating empty-state hero rendered directly on the
/// page canvas with zero enclosing box: 70dp neutral frosted superellipse badge
/// + crisp title + single-line subtitle + floating translucent capsule action.
class _SduiFramelessEmptyHero extends StatelessWidget {
  const _SduiFramelessEmptyHero({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.actionLabel,
    required this.actionIcon,
    required this.tier,
    required this.topSpacer,
    required this.onAction,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final String actionLabel;
  final IconData actionIcon;
  final GrassBagGlassTier tier;
  final double topSpacer;
  final VoidCallback onAction;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final isLiquid = ambientTier == GrassBagGlassTier.liquid;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final badgeFill = isSolid
        ? t.cardSolid
        : (t.isDark
            ? Colors.white.withValues(alpha: isLiquid ? 0.065 : 0.105)
            : Colors.white.withValues(alpha: isLiquid ? 0.68 : 0.84));
    final badgeBorder = highContrast
        ? BorderSide(color: t.sepStrong, width: 1.0)
        : (isSolid
            ? BorderSide(color: t.sep, width: 0.65)
            : BorderSide.none);
    final iconColor = t.isDark ? Color.lerp(t.primary, Colors.white, 0.22)! : t.primary;

    return Padding(
      padding: EdgeInsets.fromLTRB(24, topSpacer, 24, 36),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              key: const ValueKey('sdui-empty-hero-badge'),
              width: 70,
              height: 70,
              alignment: Alignment.center,
              decoration: ShapeDecoration(
                color: badgeFill,
                shape: RoundedSuperellipseBorder(
                  borderRadius: BorderRadius.circular(21),
                  side: badgeBorder,
                ),
              ),
              child: Icon(icon, size: 30, color: iconColor),
            ),
            const SizedBox(height: 18),
            Text(
              title,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 17.5,
                fontWeight: FontWeight.w600,
                letterSpacing: -0.3,
                color: t.text,
              ),
            ),
            const SizedBox(height: 6),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 260),
              child: Text(
                subtitle,
                textAlign: TextAlign.center,
                maxLines: 2,
                style: TextStyle(
                  fontSize: 13,
                  height: 1.42,
                  color: t.text3,
                ),
              ),
            ),
            const SizedBox(height: 20),
            GrassBagSecondaryGlassButton(
              label: actionLabel,
              icon: actionIcon,
              height: 40,
              padding: const EdgeInsets.symmetric(horizontal: 18),
              tier: tier,
              accentForeground: true,
              onTap: onAction,
            ),
          ],
        ),
      ),
    );
  }
}
