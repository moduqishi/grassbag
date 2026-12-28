import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/ui_adapter.dart';
import '../common/feature_state_widgets.dart';
import '../common/grassbag_sheets.dart';

/// Capability-driven native Apple Liquid Glass Remote Virtual Screen viewer
/// & takeover console (`capabilities.botScreen`).
///
/// Features:
/// - Floating Liquid Glass header & live status capsule (status dot, resolution,
///   ownership pill: `Agent 控制中` / `人工接管中`)
/// - Pinch-to-zoom (`InteractiveViewer`) remote desktop viewport with thumbnail
///   polling preview and `/api/display/ws` stream observation metadata
/// - Interactive takeover shortcut key strip & tap-to-click coordinate feedback
/// - Bottom floating Liquid Glass control capsule for Start/Stop, Take Over
///   (with double-confirm safety dialog & lease hint), and Hand Back to Agent.
class RemoteScreenPage extends ConsumerStatefulWidget {
  const RemoteScreenPage({
    super.key,
    this.remoteScreenPortOverride,
    this.enableThumbnailPolling = true,
  });

  final KernelRemoteScreenPort? remoteScreenPortOverride;
  final bool enableThumbnailPolling;

  @override
  ConsumerState<RemoteScreenPage> createState() => _RemoteScreenPageState();
}

class _RemoteScreenPageState extends ConsumerState<RemoteScreenPage> {
  bool _loading = true;
  bool _busy = false;
  String? _loadError;

  KernelRemoteScreenStatus _status = const KernelRemoteScreenStatus();
  KernelRemoteScreenObserveTicket? _observeTicket;
  KernelRemoteScreenThumbnail? _thumbnail;
  KernelDisplayStreamHandle? _displayStream;
  StreamSubscription<Uint8List>? _rfbSub;
  int _rfbFramesReceived = 0;

  Timer? _pollTimer;
  Offset? _lastTapNormalized;
  String _lastInputEcho = '';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_loadAll());
    });
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    unawaited(_closeDisplayStream());
    super.dispose();
  }

  Future<void> _closeDisplayStream() async {
    await _rfbSub?.cancel();
    _rfbSub = null;
    try {
      await _displayStream?.close();
    } catch (_) {}
    _displayStream = null;
  }

  KernelRemoteScreenPort? _resolvePort() =>
      widget.remoteScreenPortOverride ??
      ref.read(appProvider.notifier).remoteScreenPort;

  void _configurePolling() {
    _pollTimer?.cancel();
    if (!widget.enableThumbnailPolling || !_status.running) return;
    _pollTimer = Timer.periodic(const Duration(seconds: 4), (_) {
      if (mounted && _status.running && !_busy) {
        unawaited(_refreshThumbnail(silent: true));
      }
    });
  }

  Future<void> _loadAll({bool silent = false}) async {
    final port = _resolvePort();
    if (port == null) {
      if (mounted) {
        setState(() {
          _loading = false;
          _loadError = null;
        });
      }
      return;
    }
    if (!silent && mounted) {
      setState(() {
        _loading = true;
        _loadError = null;
      });
    }
    try {
      final status = await port.loadStatus();
      if (!mounted) return;
      setState(() {
        _status = status;
        _loading = false;
        _loadError = null;
      });
      if (status.running) {
        await Future.wait<void>([
          _observeIfNeeded(port),
          _refreshThumbnail(silent: true),
        ]);
      }
      _configurePolling();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = e.toString();
      });
    }
  }

  Future<void> _observeIfNeeded(KernelRemoteScreenPort port) async {
    if (_observeTicket != null) return;
    try {
      final ticket = await port.observeScreen();
      if (!mounted) return;
      setState(() => _observeTicket = ticket);
    } catch (_) {}
  }

  Future<void> _refreshThumbnail({bool silent = false}) async {
    final port = _resolvePort();
    if (port == null || !_status.running) return;
    try {
      final thumb = await port.fetchThumbnail(maxWidth: 1280, quality: 75);
      if (!mounted) return;
      setState(() => _thumbnail = thumb);
    } catch (e) {
      if (!silent && mounted) {
        ref.read(appProvider.notifier).showToast('刷新画面失败：$e',
            tone: ToastTone.error);
      }
    }
  }

  Future<void> _connectLiveStream() async {
    final port = _resolvePort();
    if (port == null || _busy) return;
    setState(() => _busy = true);
    try {
      await _closeDisplayStream();
      final stream = await port.openDisplayStream();
      if (!mounted) {
        await stream.close();
        return;
      }
      _displayStream = stream;
      _rfbSub = stream.rfbFrames.listen((_) {
        if (mounted) setState(() => _rfbFramesReceived += 1);
      });
      setState(() {
        _observeTicket = KernelRemoteScreenObserveTicket(
          displayTicket: stream.displayTicket,
          viewerId: stream.viewerId,
          wsUrl: stream.wsUrl,
          width: _status.width,
          height: _status.height,
        );
        _busy = false;
      });
      ref.read(appProvider.notifier).showToast('已建立实时显示通道连接',
          tone: ToastTone.ok);
    } catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      ref.read(appProvider.notifier).showToast('连接显示流失败：$e',
          tone: ToastTone.error);
    }
  }

  Future<void> _toggleStartStop() async {
    final port = _resolvePort();
    if (port == null || _busy) return;
    if (_status.running) {
      final ok = await showGrassBagConfirmDialog(
        context,
        title: '停止远程虚拟屏幕？',
        message: '停止后当前虚拟桌面中的浏览器或 GUI 会话将关闭。',
        confirmLabel: '确认停止',
        isDestructive: true,
      );
      if (!ok || !mounted) return;
    }
    setState(() => _busy = true);
    try {
      if (_status.running) {
        await _closeDisplayStream();
        final next = await port.stopScreen();
        if (!mounted) return;
        setState(() {
          _status = next;
          _observeTicket = null;
          _thumbnail = null;
          _busy = false;
        });
        _configurePolling();
        ref.read(appProvider.notifier).showToast('远程虚拟屏幕已停止',
            tone: ToastTone.info);
      } else {
        final next = await port.startScreen();
        if (!mounted) return;
        setState(() {
          _status = next;
          _busy = false;
        });
        await Future.wait<void>([
          _observeIfNeeded(port),
          _refreshThumbnail(silent: true),
        ]);
        _configurePolling();
        ref.read(appProvider.notifier).showToast('远程虚拟屏幕已启动',
            tone: ToastTone.ok);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      ref.read(appProvider.notifier).showToast('屏幕操作失败：$e',
          tone: ToastTone.error);
    }
  }

  Future<void> _installRuntime() async {
    final port = _resolvePort();
    if (port == null || _busy) return;
    setState(() => _busy = true);
    try {
      final msg = await port.installScreen();
      if (!mounted) return;
      setState(() => _busy = false);
      ref.read(appProvider.notifier).showToast(msg, tone: ToastTone.ok);
      unawaited(_loadAll(silent: true));
    } catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      ref.read(appProvider.notifier).showToast('安装依赖失败：$e',
          tone: ToastTone.error);
    }
  }

  Future<void> _takeOverOrHandBack() async {
    final port = _resolvePort();
    if (port == null || _busy || !_status.running) return;
    final takingOver = !_status.isHumanControl;
    final confirmed = await showGrassBagConfirmDialog(
      context,
      title: takingOver ? '确认人工接管远程屏幕？' : '确认交还控制权给 Agent？',
      message: takingOver
          ? '接管期间将获取交互控制租约（默认 120 秒，可随时续期或交还），智能体将暂停鼠标与键盘输入，便于你完成登录或验证码操作。'
          : '交还后智能体将立即恢复对该虚拟屏幕的自动化操作权限。',
      confirmLabel: takingOver ? '确认接管' : '交还 Agent',
    );
    if (!confirmed || !mounted) return;

    setState(() => _busy = true);
    try {
      final viewerId = _observeTicket?.viewerId;
      final lease = takingOver
          ? await port.acquireControlLease(viewerId: viewerId, ttlSeconds: 120)
          : await port.releaseControlLease(viewerId: viewerId);
      if (!mounted) return;
      setState(() {
        _status = KernelRemoteScreenStatus(
          installed: _status.installed,
          running: _status.running,
          width: _status.width,
          height: _status.height,
          controlOwner: lease.owner,
          leaseHolder: lease.viewerId,
          leaseExpiresInSeconds: lease.ttlSeconds,
          activeViewers: _status.activeViewers,
          detail: lease.message,
        );
        _busy = false;
      });
      ref.read(appProvider.notifier).showToast(
            lease.message.isNotEmpty
                ? lease.message
                : (takingOver ? '已进入人工接管模式' : '已交还控制权给 Agent'),
            tone: ToastTone.ok,
          );
    } catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      ref.read(appProvider.notifier).showToast('切换控制权失败：$e',
          tone: ToastTone.error);
    }
  }

  void _sendShortcutKey(String label, List<int> rfbBytes) {
    if (!_status.isHumanControl) return;
    _displayStream?.sendRfb(Uint8List.fromList(rfbBytes));
    setState(() => _lastInputEcho = '已发送按键：$label');
  }

  void _handleViewportTap(TapUpDetails details, Size boxSize) {
    if (!_status.isHumanControl || boxSize.width <= 0 || boxSize.height <= 0) {
      return;
    }
    final nx = (details.localPosition.dx / boxSize.width).clamp(0.0, 1.0);
    final ny = (details.localPosition.dy / boxSize.height).clamp(0.0, 1.0);
    final px = (nx * _status.width).round();
    final py = (ny * _status.height).round();
    // RFB PointerEvent (type=5, mask=1, x, y)
    _displayStream?.sendRfb(
      Uint8List.fromList(<int>[
        5,
        1,
        (px >> 8) & 0xFF,
        px & 0xFF,
        (py >> 8) & 0xFF,
        py & 0xFF,
      ]),
    );
    setState(() {
      _lastTapNormalized = Offset(nx, ny);
      _lastInputEcho = '点击坐标 ($px, $py)';
    });
  }

  @override
  Widget build(BuildContext context) {
    final slice = ref.watch(
      appProvider.select(
        (s) => (
          glassTier: s.glassTier,
          screenCap: s.kernel.capabilities.botScreen,
        ),
      ),
    );
    final t = GrassBagTokens.of(context);
    final metrics = GbViewportMetrics.of(context);
    final topPad = metrics.effectiveTopInset;
    final botPad = metrics.bottomSafeInset;
    final isWide = MediaQuery.sizeOf(context).width >= 760;
    final port = _resolvePort();
    final canUse = widget.remoteScreenPortOverride != null || slice.screenCap;

    final ownershipLabel =
        _status.isHumanControl ? '人工接管中' : 'Agent 控制中';
    final ownershipTone = _status.isHumanControl
        ? GrassBagFeatureStatusTone.warning
        : GrassBagFeatureStatusTone.primary;

    return GrassBagGlassPage(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: GrassBagScrollProgressHost(
          builder: (context, scrollProgress) => Stack(
            children: [
              Positioned.fill(
                child: Center(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: isWide ? 840 : double.infinity,
                    ),
                    child: RefreshIndicator.adaptive(
                      edgeOffset: topPad + 74,
                      onRefresh: () => _loadAll(silent: true),
                      child: CustomScrollView(
                        physics: const BouncingScrollPhysics(
                          parent: AlwaysScrollableScrollPhysics(),
                        ),
                        slivers: [
                          SliverPadding(
                            padding: EdgeInsets.fromLTRB(
                              16,
                              topPad + 76,
                              16,
                              110 + botPad,
                            ),
                            sliver: SliverToBoxAdapter(
                              child: !canUse
                                  ? GrassBagFeatureEmptyCard(
                                      icon: CupertinoIcons.desktopcomputer,
                                      title: '当前内核未开放远程虚拟屏幕',
                                      subtitle: '连接支持远程桌面观察与接管租约的主机后即可启用。',
                                      tier: slice.glassTier,
                                    )
                                  : _loading
                                      ? const Padding(
                                          padding: EdgeInsets.symmetric(
                                            vertical: 54,
                                          ),
                                          child: Center(
                                            child: GrassBagActivityIndicator(
                                              radius: 13,
                                            ),
                                          ),
                                        )
                                      : port == null
                                          ? GrassBagFeatureEmptyCard(
                                              icon: CupertinoIcons
                                                  .wifi_exclamationmark,
                                              title: '尚未连接到远程主机',
                                              subtitle:
                                                  '连接在线主机后即可观察远程虚拟屏幕并在需要时人工接管操作。',
                                              tier: slice.glassTier,
                                            )
                                          : Column(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.stretch,
                                              children: [
                                                if (_loadError != null) ...[
                                                  GrassBagStatusBanner(
                                                    tone: GrassBagBannerTone
                                                        .error,
                                                    icon: CupertinoIcons
                                                        .exclamationmark_triangle_fill,
                                                    title: '加载屏幕状态失败',
                                                    message: _loadError!,
                                                    borderRadius: 16,
                                                  ),
                                                  const SizedBox(height: 12),
                                                ],

                                                // Top Floating Telemetry & Ownership Strip
                                                GrassBagCard(
                                                  padding: const EdgeInsets
                                                      .symmetric(
                                                    horizontal: 14,
                                                    vertical: 11,
                                                  ),
                                                  child: Wrap(
                                                    spacing: 8,
                                                    runSpacing: 8,
                                                    crossAxisAlignment:
                                                        WrapCrossAlignment
                                                            .center,
                                                    children: [
                                                      GrassBagFeatureStatusPill(
                                                        label: _status.running
                                                            ? '虚拟桌面运行中'
                                                            : (_status.installed
                                                                ? '已停止'
                                                                : '未安装运行时'),
                                                        tone: _status.running
                                                            ? GrassBagFeatureStatusTone
                                                                .success
                                                            : GrassBagFeatureStatusTone
                                                                .neutral,
                                                        showDot:
                                                            _status.running,
                                                      ),
                                                      GrassBagFeatureStatusPill(
                                                        label: _status
                                                            .resolutionLabel,
                                                        tone:
                                                            GrassBagFeatureStatusTone
                                                                .neutral,
                                                        icon: CupertinoIcons
                                                            .rectangle_expand_vertical,
                                                      ),
                                                      GrassBagFeatureStatusPill(
                                                        label: ownershipLabel,
                                                        tone: ownershipTone,
                                                        showDot: _status
                                                            .isHumanControl,
                                                      ),
                                                      if (_status
                                                              .isHumanControl &&
                                                          _status.leaseExpiresInSeconds !=
                                                              null)
                                                        GrassBagFeatureStatusPill(
                                                          label:
                                                              '租约 ${_status.leaseExpiresInSeconds}s',
                                                          tone:
                                                              GrassBagFeatureStatusTone
                                                                  .warning,
                                                          compact: true,
                                                        ),
                                                      if (_observeTicket !=
                                                          null)
                                                        GrassBagFeatureStatusPill(
                                                          label: _displayStream !=
                                                                  null
                                                              ? 'WS 实时流 ($_rfbFramesReceived 帧)'
                                                              : '票据已签发 · ${_observeTicket!.viewerId}',
                                                          tone:
                                                              GrassBagFeatureStatusTone
                                                                  .primary,
                                                          compact: true,
                                                        ),
                                                    ],
                                                  ),
                                                ),
                                                const SizedBox(height: 12),

                                                // Pinch-to-Zoom Remote Viewport Card
                                                _buildViewportCard(
                                                  t,
                                                  slice.glassTier,
                                                ),
                                                const SizedBox(height: 12),

                                                // Human Takeover Shortcut Key Strip
                                                if (_status.running)
                                                  _buildInputAssistCard(
                                                    t,
                                                    slice.glassTier,
                                                  ),
                                              ],
                                            ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),

              // Floating Liquid Glass Top Header
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: GrassBagUnifiedHeader(
                  title: '远程虚拟屏幕',
                  subtitle: _status.running
                      ? '${_status.resolutionLabel} · $ownershipLabel'
                      : '虚拟桌面观察与安全人工接管',
                  tier: slice.glassTier,
                  scrollProgressListenable: scrollProgress,
                  onBack: () => Navigator.of(context).maybePop(),
                  trailing: GrassBagGlassCircleButton(
                    icon: CupertinoIcons.refresh,
                    tooltip: '刷新画面',
                    tier: slice.glassTier,
                    useOwnLayer: false,
                    onTap: () => unawaited(_loadAll()),
                  ),
                ),
              ),

              // Bottom Floating Liquid Glass Control Capsule
              if (canUse && port != null && !_loading)
                Positioned(
                  left: 16,
                  right: 16,
                  bottom: 14 + botPad,
                  child: Center(
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        maxWidth: isWide ? 620 : double.infinity,
                      ),
                      child: GrassBagFresnelGlassSurface(
                        borderRadius: 28,
                        elevated: true,
                        tintColor: t.isDark
                            ? const Color(0xCC161B26)
                            : Colors.white.withValues(alpha: 0.88),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 10,
                        ),
                        child: Row(
                          children: [
                            if (!_status.installed)
                              Expanded(
                                child: GrassBagPrimaryGlassButton(
                                  label: _busy ? '安装中…' : '安装虚拟屏幕依赖',
                                  icon: CupertinoIcons.arrow_down_circle_fill,
                                  height: 40,
                                  tier: slice.glassTier,
                                  insideGlass: true,
                                  enabled: !_busy,
                                  onTap: () => unawaited(_installRuntime()),
                                ),
                              )
                            else ...[
                              GrassBagSecondaryGlassButton(
                                label: _status.running ? '停止' : '启动屏幕',
                                icon: _status.running
                                    ? CupertinoIcons.stop_fill
                                    : CupertinoIcons.play_fill,
                                height: 40,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 14,
                                ),
                                tier: slice.glassTier,
                                insideGlass: true,
                                enabled: !_busy,
                                onTap: () => unawaited(_toggleStartStop()),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: GrassBagPrimaryGlassButton(
                                  label: _status.isHumanControl
                                      ? '交还 Agent'
                                      : '人工接管',
                                  icon: _status.isHumanControl
                                      ? CupertinoIcons.arrow_uturn_left_circle_fill
                                      : CupertinoIcons.hand_draw_fill,
                                  height: 40,
                                  tier: slice.glassTier,
                                  insideGlass: true,
                                  enabled: !_busy && _status.running,
                                  onTap: () => unawaited(_takeOverOrHandBack()),
                                ),
                              ),
                              if (_status.running) ...[
                                const SizedBox(width: 8),
                                GrassBagGlassCircleButton(
                                  icon: _displayStream != null
                                      ? CupertinoIcons.checkmark_alt_circle_fill
                                      : CupertinoIcons.bolt_horizontal_circle_fill,
                                  tooltip: '连接 WS 实时画面流',
                                  size: 40,
                                  tier: slice.glassTier,
                                  useOwnLayer: false,
                                  onTap: () => unawaited(_connectLiveStream()),
                                ),
                              ],
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
                ),

              const GrassBagToastOverlay(bottomOffset: 92),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildViewportCard(GrassBagTokens t, GrassBagGlassTier tier) {
    final hasThumbBytes = _thumbnail != null && _thumbnail!.bytes.isNotEmpty;
    final aspect = _status.height > 0 ? (_status.width / _status.height) : 1.6;

    return GrassBagCard(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(
                CupertinoIcons.macwindow,
                size: 15,
                color: _status.isHumanControl ? t.warn : t.primary,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  _status.isHumanControl
                      ? '人工接管视口 · 双指缩放，轻触发送点击'
                      : '实时观察视口 · 双指可无级缩放',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.2,
                    fontWeight: FontWeight.w600,
                    color: t.text2,
                  ),
                ),
              ),
              if (_status.running)
                GrassBagSpringTap(
                  onTap: () => unawaited(_refreshThumbnail()),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    child: Text(
                      '刷新缩略图',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: t.primary,
                      ),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 10),
          AspectRatio(
            aspectRatio: aspect.clamp(1.25, 1.85),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(16),
              child: Container(
                decoration: BoxDecoration(
                  color: t.isDark
                      ? const Color(0xFF0C111C)
                      : const Color(0xFF111827),
                  border: Border.all(
                    color: _status.isHumanControl
                        ? t.warn.withValues(alpha: 0.72)
                        : t.sep,
                    width: _status.isHumanControl ? 1.8 : 1.0,
                  ),
                  borderRadius: BorderRadius.circular(16),
                ),
                child: !_status.running
                    ? Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              CupertinoIcons.desktopcomputer,
                              size: 36,
                              color: Colors.white.withValues(alpha: 0.45),
                            ),
                            const SizedBox(height: 8),
                            Text(
                              '虚拟屏幕未启动',
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                                color: Colors.white.withValues(alpha: 0.85),
                              ),
                            ),
                            const SizedBox(height: 3),
                            Text(
                              '点击下方「启动屏幕」即可建立独立虚拟桌面会话',
                              style: TextStyle(
                                fontSize: 11.5,
                                color: Colors.white.withValues(alpha: 0.55),
                              ),
                            ),
                          ],
                        ),
                      )
                    : LayoutBuilder(
                        builder: (context, constraints) {
                          return InteractiveViewer(
                            minScale: 1.0,
                            maxScale: 3.5,
                            child: GestureDetector(
                              onTapUp: (d) =>
                                  _handleViewportTap(d, constraints.biggest),
                              child: Stack(
                                fit: StackFit.expand,
                                children: [
                                  if (hasThumbBytes)
                                    Image.memory(
                                      _thumbnail!.bytes,
                                      fit: BoxFit.cover,
                                      gaplessPlayback: true,
                                    )
                                  else
                                    _buildLiveDesktopCanvasFallback(t),
                                  if (_lastTapNormalized != null &&
                                      _status.isHumanControl)
                                    Positioned(
                                      left: (_lastTapNormalized!.dx *
                                                  constraints.maxWidth -
                                              11)
                                          .clamp(0, constraints.maxWidth - 22),
                                      top: (_lastTapNormalized!.dy *
                                                  constraints.maxHeight -
                                              11)
                                          .clamp(0, constraints.maxHeight - 22),
                                      child: Container(
                                        width: 22,
                                        height: 22,
                                        decoration: BoxDecoration(
                                          shape: BoxShape.circle,
                                          border: Border.all(
                                            color: t.warn,
                                            width: 2,
                                          ),
                                          color: t.warn.withValues(alpha: 0.28),
                                        ),
                                      ),
                                    ),
                                  Positioned(
                                    left: 10,
                                    bottom: 10,
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 9,
                                        vertical: 4,
                                      ),
                                      decoration: BoxDecoration(
                                        color:
                                            Colors.black.withValues(alpha: 0.58),
                                        borderRadius: BorderRadius.circular(10),
                                      ),
                                      child: Text(
                                        _observeTicket != null &&
                                                _observeTicket!.wsUrl.isNotEmpty
                                            ? '/api/display/ws · ${_status.resolutionLabel}'
                                            : _status.resolutionLabel,
                                        style: const TextStyle(
                                          fontFamily: 'monospace',
                                          fontSize: 10.5,
                                          color: Colors.white,
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLiveDesktopCanvasFallback(GrassBagTokens t) {
    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFF0F172A), Color(0xFF1E293B), Color(0xFF172554)],
        ),
      ),
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Simulated desktop window chrome for crisp live-session preview when
          // awaiting the first JPEG thumbnail frame.
          Row(
            children: [
              for (final c in const [
                Color(0xFFEF4444),
                Color(0xFFF59E0B),
                Color(0xFF22C55E),
              ]) ...[
                Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(color: c, shape: BoxShape.circle),
                ),
                const SizedBox(width: 5),
              ],
              const SizedBox(width: 6),
              Expanded(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.09),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    'https://console.internal/oauth-verify · Xvnc Desktop',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 10,
                      color: Colors.white.withValues(alpha: 0.78),
                    ),
                  ),
                ),
              ),
            ],
          ),
          const Spacer(),
          Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  _status.isHumanControl
                      ? CupertinoIcons.hand_draw_fill
                      : CupertinoIcons.eye_fill,
                  size: 28,
                  color: _status.isHumanControl
                      ? const Color(0xFFFBBF24)
                      : const Color(0xFF60A5FA),
                ),
                const SizedBox(height: 6),
                Text(
                  _status.isHumanControl
                      ? '人工接管已激活 · 可直接点击画面或发送快捷键'
                      : '远程虚拟桌面已连接 · 正在同步画面流',
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                  ),
                ),
                if (_status.detail.isNotEmpty) ...[
                  const SizedBox(height: 3),
                  Text(
                    _status.detail,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 11,
                      color: Colors.white.withValues(alpha: 0.65),
                    ),
                  ),
                ],
              ],
            ),
          ),
          const Spacer(),
        ],
      ),
    );
  }

  Widget _buildInputAssistCard(GrassBagTokens t, GrassBagGlassTier tier) {
    const shortcuts = <(String, List<int>)>[
      ('Esc', [4, 1, 0, 0, 0, 0, 0xFF, 0x1B]),
      ('Tab', [4, 1, 0, 0, 0, 0, 0xFF, 0x09]),
      ('Enter', [4, 1, 0, 0, 0, 0, 0xFF, 0x0D]),
      ('Cmd+C', [4, 1, 0, 0, 0, 0, 0x00, 0x63]),
      ('Cmd+V', [4, 1, 0, 0, 0, 0, 0x00, 0x76]),
      ('Del', [4, 1, 0, 0, 0, 0, 0xFF, 0x08]),
      ('Up', [4, 1, 0, 0, 0, 0, 0xFF, 0x52]),
      ('Down', [4, 1, 0, 0, 0, 0, 0xFF, 0x54]),
    ];

    return GrassBagCard(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                '接管快捷按键条',
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w700,
                  color: t.text,
                ),
              ),
              const Spacer(),
              Text(
                _lastInputEcho.isNotEmpty
                    ? _lastInputEcho
                    : (_status.isHumanControl ? '点击按键即时透传' : '请先开启「人工接管」'),
                style: TextStyle(
                  fontSize: 11.5,
                  color: _status.isHumanControl ? t.warn : t.text3,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 7,
            runSpacing: 7,
            children: [
              for (final item in shortcuts)
                GrassBagSecondaryGlassButton(
                  label: item.$1,
                  height: 32,
                  padding: const EdgeInsets.symmetric(horizontal: 11),
                  tier: tier,
                  insideGlass: true,
                  enabled: _status.isHumanControl,
                  onTap: () => _sendShortcutKey(item.$1, item.$2),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
