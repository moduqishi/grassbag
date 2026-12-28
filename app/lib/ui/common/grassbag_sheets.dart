import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart' show SchedulerPhase;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

import '../../services/native_bridge.dart';
import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/ui_adapter.dart';
import '../features/presets_manager_page.dart';
import '../web/deepseek_signin_page.dart';
import '../web/remote_web_login_page.dart';
import '../web/web_embed.dart';
import 'file_preview_sheet.dart';
import 'preview_highlight_utils.dart';
import 'qr_pair_scanner_page.dart';
import 'remote_host_connect_card.dart';
import 'temporary_attachment_preview.dart';

/// Root navigator key used by [GrassBagGlobalToastHost] so toasts tapped above
/// root-navigator modal sheets can still open error detail sheets safely.
final GlobalKey<NavigatorState> grassBagNavigatorKey = GlobalKey<NavigatorState>();

/// Tracks active modal sheet depth so global toasts always render ABOVE open sheets
/// without colliding with either half-sheets or expanded full-height sheet headers.
final ValueNotifier<int> _grassBagOpenSheetDepth = ValueNotifier<int>(0);
final ValueNotifier<int> _grassBagExpandedSheetDepth = ValueNotifier<int>(0);

class _GlobalToastScope extends InheritedWidget {
  const _GlobalToastScope({
    required this.bottomOffsetNotifier,
    required this.registerOffset,
    required this.unregisterOffset,
    required super.child,
  });

  final ValueNotifier<double> bottomOffsetNotifier;
  final void Function(Object token, double offset) registerOffset;
  final void Function(Object token) unregisterOffset;

  static _GlobalToastScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_GlobalToastScope>();

  @override
  bool updateShouldNotify(_GlobalToastScope oldWidget) =>
      bottomOffsetNotifier != oldWidget.bottomOffsetNotifier;
}

/// Mounted once in [MaterialApp.builder] so every [GrassBagToastOverlay] across
/// pages and modal sheets coalesces into a single top-most Liquid Glass toast layer.
class GrassBagGlobalToastHost extends StatefulWidget {
  const GrassBagGlobalToastHost({super.key, required this.child});
  final Widget child;

  @override
  State<GrassBagGlobalToastHost> createState() => _GrassBagGlobalToastHostState();
}

class _GrassBagGlobalToastHostState extends State<GrassBagGlobalToastHost> {
  final ValueNotifier<double> _bottomOffset = ValueNotifier<double>(28.0);
  final List<({Object token, double offset})> _offsetStack = [];

  void _syncTopOffset() {
    final next = _offsetStack.isEmpty ? 28.0 : _offsetStack.last.offset;
    if ((_bottomOffset.value - next).abs() > 0.5) {
      _bottomOffset.value = next;
    }
  }

  void _registerOffset(Object token, double offset) {
    final idx = _offsetStack.indexWhere((e) => identical(e.token, token));
    if (idx >= 0) {
      _offsetStack[idx] = (token: token, offset: offset);
    } else {
      _offsetStack.add((token: token, offset: offset));
    }
    _syncTopOffset();
  }

  void _unregisterOffset(Object token) {
    final before = _offsetStack.length;
    _offsetStack.removeWhere((e) => identical(e.token, token));
    if (_offsetStack.length != before) {
      _syncTopOffset();
    }
  }

  @override
  void dispose() {
    _offsetStack.clear();
    _bottomOffset.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return _GlobalToastScope(
      bottomOffsetNotifier: _bottomOffset,
      registerOffset: _registerOffset,
      unregisterOffset: _unregisterOffset,
      child: Stack(
        fit: StackFit.expand,
        children: [
          widget.child,
          ValueListenableBuilder<int>(
            valueListenable: _grassBagOpenSheetDepth,
            builder: (_, sheetDepth, __) => ValueListenableBuilder<int>(
              valueListenable: _grassBagExpandedSheetDepth,
              builder: (_, expandedDepth, __) => ValueListenableBuilder<double>(
                valueListenable: _bottomOffset,
                builder: (_, pageBottom, __) {
                  // Half-sheets leave the top of screen open -> anchor top; expanded sheets occupy
                  // up to viewPad.top + 16 -> float cleanly above the bottom action bar instead of
                  // covering the sheet's title and Close/Collapse buttons!
                  final useTopAnchor = sheetDepth > 0 && expandedDepth <= 0;
                  final resolvedBottom = expandedDepth > 0
                      ? 84.0
                      : (sheetDepth > 0 ? 24.0 : pageBottom);
                  return GrassBagToastOverlay(
                    bottomOffset: resolvedBottom,
                    includeKeyboardInset: true,
                    isGlobalHost: true,
                    anchorTop: useTopAnchor,
                  );
                },
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Mathematically bottom-centered Liquid Glass Toast using authentic iOS 26
/// smooth appear/disappear curves. Warning/error toasts stay tappable so users
/// can inspect and copy the full error detail instead of losing clipped errors.
class GrassBagToastOverlay extends ConsumerStatefulWidget {
  const GrassBagToastOverlay({
    super.key,
    required this.bottomOffset,
    this.includeKeyboardInset = true,
    this.isGlobalHost = false,
    this.anchorTop = false,
  });
  final double bottomOffset;
  final bool includeKeyboardInset;
  final bool isGlobalHost;
  final bool anchorTop;

  @override
  ConsumerState<GrassBagToastOverlay> createState() => _GrassBagToastOverlayState();
}

class _GrassBagToastOverlayState extends ConsumerState<GrassBagToastOverlay> {
  GrassBagToastMessage? _retainedToast;
  bool _dismissedBySwipe = false;
  final Object _offsetToken = Object();
  _GlobalToastScope? _registeredScope;
  double? _lastRegisteredBottomOffset;
  bool? _lastRegisteredCurrent;

  @override
  void dispose() {
    final scope = _registeredScope;
    if (scope != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        scope.unregisterOffset(_offsetToken);
      });
    }
    super.dispose();
  }

  void _openErrorDetail(
    BuildContext context,
    WidgetRef ref,
    GrassBagToastMessage toast,
  ) {
    final trimmedDetail = toast.detail?.trim() ?? '';
    final trimmedText = toast.text.trim();
    final fullText = (trimmedDetail.isNotEmpty &&
            trimmedText != trimmedDetail &&
            !trimmedText.endsWith(trimmedDetail))
        ? '${toast.text}\n\n$trimmedDetail'
        : toast.text;
    final ctrl = ref.read(appProvider.notifier);
    ctrl.dismissToast();
    final navCtx = grassBagNavigatorKey.currentContext ?? context;
    final navT = GrassBagTokens.of(navCtx);
    final isErr = toast.tone == ToastTone.error;
    final isWarn = toast.tone == ToastTone.warn;
    showGrassBagSheet<void>(
      navCtx,
      title: isErr ? '异常详情' : (isWarn ? '警告详情' : '提示详情'),
      icon: isErr
          ? CupertinoIcons.exclamationmark_triangle_fill
          : (isWarn
              ? CupertinoIcons.exclamationmark_circle_fill
              : CupertinoIcons.info_circle_fill),
      iconColor: isErr ? navT.err : (isWarn ? navT.warn : navT.primary),
      expandable: true,
      bodyBuilder: (ctx) {
        final t = GrassBagTokens.of(ctx);
        final container = ProviderScope.containerOf(ctx, listen: false);
        final tier = container.read(appProvider).glassTier;
        final safeCtrl = container.read(appProvider.notifier);
        final metrics = GrassBagSheetMetrics.maybeOf(ctx);
        final maxDetailH = (metrics != null && metrics.expanded)
            ? math.max(280.0, metrics.maxBodyHeight - 92.0)
            : 280.0;
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            GrassBagFresnelGlassSurface(
              borderRadius: 16,
              innerWell: true,
              tintColor: isErr ? t.errSoft : (isWarn ? t.warnSoft : null),
              padding: const EdgeInsets.all(14),
              child: ConstrainedBox(
                constraints: BoxConstraints(maxHeight: maxDetailH),
                child: SingleChildScrollView(
                  physics: const BouncingScrollPhysics(),
                  child: SelectableText(
                    fullText,
                    contextMenuBuilder: buildGrassBagEditableContextMenu,
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 12.2,
                      height: 1.52,
                      color: t.text,
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 14),
            Row(
              children: [
                Expanded(
                  child: GrassBagSecondaryGlassButton(
                    label: '关闭',
                    tier: tier,
                    insideGlass: true,
                    onTap: () => Navigator.of(ctx).pop(),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: GrassBagPrimaryGlassButton(
                    label: '复制详情',
                    icon: CupertinoIcons.doc_on_doc,
                    tier: tier,
                    insideGlass: true,
                    onTap: () {
                      Clipboard.setData(ClipboardData(text: fullText));
                      Navigator.of(ctx).pop();
                      safeCtrl.showToast(
                        isErr ? '已复制异常详情' : '已复制提示详情',
                        tone: ToastTone.ok,
                      );
                    },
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
    final globalScope = _GlobalToastScope.maybeOf(context);
    if (!widget.isGlobalHost && globalScope != null) {
      _registeredScope = globalScope;
      final isCurrentRoute = ModalRoute.of(context)?.isCurrent ?? true;
      if (isCurrentRoute) {
        if (_lastRegisteredCurrent != true ||
            _lastRegisteredBottomOffset != widget.bottomOffset) {
          _lastRegisteredCurrent = true;
          _lastRegisteredBottomOffset = widget.bottomOffset;
          final offset = widget.bottomOffset;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && (ModalRoute.of(context)?.isCurrent ?? true)) {
              globalScope.registerOffset(_offsetToken, offset);
            }
          });
        }
      } else {
        _lastRegisteredCurrent = false;
      }
      // Must return Positioned (never a non-positioned SizedBox.shrink()) so pages whose
      // Stack contains only Positioned children + GrassBagToastOverlay don't collapse to 0x0!
      return const Positioned(
        left: 0,
        bottom: 0,
        child: SizedBox.shrink(),
      );
    }

    final toast = ref.watch(appProvider.select((s) => s.toast));
    final tier = ref.watch(appProvider.select((s) => s.glassTier));
    final t = GrassBagTokens.of(context);
    if (toast != null) {
      if (_retainedToast?.id != toast.id) {
        _dismissedBySwipe = false;
      }
      _retainedToast = toast;
    }
    final displayToast = toast ?? _retainedToast;
    final isVisible = toast != null;

    // When no toast is visible AND its reverse exit animation has finished, unmount the
    // viewInsets-subscribing host completely so the root overlay leaks ZERO 120Hz rebuilds!
    if (displayToast == null) {
      return const Positioned(
        left: 0,
        bottom: 0,
        child: SizedBox.shrink(),
      );
    }

    final isAlertTone =
        displayToast.tone == ToastTone.error || displayToast.tone == ToastTone.warn;
    final toneColor = switch (displayToast.tone) {
      ToastTone.ok => t.ok,
      ToastTone.warn => t.warn,
      ToastTone.error => t.err,
      ToastTone.info => t.primary,
    };
    final isInspectable =
        (displayToast.detail != null && displayToast.detail!.trim().isNotEmpty) ||
            (isAlertTone && displayToast.text.trim().length > 48);
    final isCurrentRoute = widget.isGlobalHost || (ModalRoute.of(context)?.isCurrent ?? true);
    return _ToastPositionedHost(
      visible: isVisible,
      tier: tier,
      bottomOffset: widget.bottomOffset,
      includeKeyboardInset: widget.includeKeyboardInset && isCurrentRoute,
      anchorTop: widget.anchorTop,
      suppressExitSlide: _dismissedBySwipe,
      onExited: () {
        if (mounted && ref.read(appProvider).toast == null && _retainedToast != null) {
          setState(() {
            _retainedToast = null;
            _dismissedBySwipe = false;
          });
        }
      },
      child: Semantics(
        key: const ValueKey('toast-host-semantics'),
        liveRegion: true,
        label: displayToast.text,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 360),
            child: Material(
              type: MaterialType.transparency,
              child: _ToastSwipeDismissHost(
                key: ValueKey('toast-swipe-${displayToast.id}'),
                anchorTop: widget.anchorTop,
                onDismiss: () {
                  _dismissedBySwipe = true;
                  ref.read(appProvider.notifier).dismissToast();
                },
                child: GrassBagSpringTap(
                  pressedScale: 0.96,
                  borderRadius: isAlertTone ? 20 : 999,
                  enablePointerGlow: false,
                  haptic: true,
                  onTap: isInspectable
                      ? () => _openErrorDetail(context, ref, displayToast)
                      : () => ref.read(appProvider.notifier).dismissToast(),
                  child: GrassBagGlass(
                    tier: tier,
                    borderRadius: isAlertTone ? 20 : 999,
                    height: isAlertTone ? null : 40,
                    elevated: true,
                    interactiveGlow: false,
                    useSheetSettings: true,
                    isDialog: true,
                    padding: EdgeInsets.symmetric(
                      horizontal: 13,
                      vertical: isAlertTone ? 10 : 8,
                    ),
                    // Keep ONE persistent GrassBagGlass pill and crossfade only the inner content
                    // with non-overlapping curves -> ZERO stacked refractive glass ghosting!
                    child: AnimatedSwitcher(
                      duration: GrassBagMotion.duration(context, const Duration(milliseconds: 190)),
                      switchInCurve: GrassBagMotion.nonOverlappingInCurve,
                      switchOutCurve: GrassBagMotion.nonOverlappingOutCurve,
                      child: Row(
                        key: ValueKey('toast-${displayToast.id}'),
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 22,
                            height: 22,
                            decoration: BoxDecoration(
                              color: toneColor.withValues(alpha: t.isDark ? 0.18 : 0.12),
                              shape: BoxShape.circle,
                            ),
                            child: Icon(
                              switch (displayToast.tone) {
                                ToastTone.ok => CupertinoIcons.checkmark_alt,
                                ToastTone.warn => CupertinoIcons.exclamationmark,
                                ToastTone.error => CupertinoIcons.exclamationmark_triangle_fill,
                                ToastTone.info => CupertinoIcons.sparkles,
                              },
                              size: displayToast.tone == ToastTone.error ? 12 : 13,
                              color: toneColor,
                            ),
                          ),
                          const SizedBox(width: 9),
                          Flexible(
                            child: Text(
                              displayToast.text,
                              maxLines: isAlertTone ? 2 : 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13,
                                height: 1.3,
                                fontWeight: FontWeight.w600,
                                letterSpacing: -0.15,
                                color: t.text,
                                decoration: TextDecoration.none,
                              ),
                            ),
                          ),
                          if (isInspectable) ...[
                            const SizedBox(width: 8),
                            Text(
                              '详情',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                                color: toneColor,
                                decoration: TextDecoration.none,
                              ),
                            ),
                            const SizedBox(width: 2),
                            Icon(
                              CupertinoIcons.chevron_right,
                              size: 11,
                              color: toneColor,
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Live spring vertical swipe-to-dismiss wrapper for toasts:
/// - Bottom-anchored toasts: subtle upward rubber-band, 1:1 downward dismiss tracking.
/// - Top-anchored toasts: subtle downward rubber-band, 1:1 upward dismiss tracking.
class _ToastSwipeDismissHost extends StatefulWidget {
  const _ToastSwipeDismissHost({
    super.key,
    required this.onDismiss,
    required this.child,
    this.anchorTop = false,
  });

  final VoidCallback onDismiss;
  final Widget child;
  final bool anchorTop;

  @override
  State<_ToastSwipeDismissHost> createState() => _ToastSwipeDismissHostState();
}

class _ToastSwipeDismissHostState extends State<_ToastSwipeDismissHost>
    with SingleTickerProviderStateMixin {
  late final SingleSpringController _dragSpring = SingleSpringController(
    vsync: this,
    spring: GlassSpring.snappy(duration: const Duration(milliseconds: 240)),
    initialValue: 0.0,
  );
  bool _dismissed = false;

  @override
  void dispose() {
    _dragSpring.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final top = widget.anchorTop;
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onVerticalDragUpdate: (d) {
        if (_dismissed) return;
        final cur = _dragSpring.value;
        final dy = d.delta.dy;
        final double next;
        if (top) {
          next = (cur > 0 || (cur == 0 && dy > 0))
              ? (cur + dy * 0.18).clamp(0.0, 16.0)
              : (cur + dy).clamp(-120.0, 0.0);
        } else {
          next = (cur < 0 || (cur == 0 && dy < 0))
              ? (cur + dy * 0.18).clamp(-16.0, 0.0)
              : (cur + dy).clamp(0.0, 120.0);
        }
        _dragSpring.setValue(next);
      },
      onVerticalDragEnd: (d) {
        if (_dismissed) return;
        final vel = d.primaryVelocity ?? 0.0;
        final reduceMotion = GrassBagMotion.reduceMotion(context);
        final shouldDismiss = top
            ? (_dragSpring.value < -28.0 || vel < -220.0)
            : (_dragSpring.value > 28.0 || vel > 220.0);
        if (shouldDismiss) {
          _dismissed = true;
          GrassBagHaptics.selection();
          if (!reduceMotion) {
            if (top) {
              _dragSpring.animateTo(-96.0, fromVelocity: math.min(vel, -320.0));
            } else {
              _dragSpring.animateTo(96.0, fromVelocity: math.max(vel, 320.0));
            }
          }
          widget.onDismiss();
        } else if (reduceMotion) {
          _dragSpring.setValue(0.0);
        } else {
          _dragSpring.animateTo(0.0, fromVelocity: vel);
        }
      },
      onVerticalDragCancel: () {
        if (_dismissed) return;
        if (GrassBagMotion.reduceMotion(context)) {
          _dragSpring.setValue(0.0);
        } else {
          _dragSpring.animateTo(0.0);
        }
      },
      child: ListenableBuilder(
        listenable: _dragSpring,
        child: widget.child,
        builder: (_, child) => Transform.translate(
          offset: Offset(0, _dragSpring.value),
          child: child,
        ),
      ),
    );
  }
}

/// Isolated leaf widget mounted ONLY while a toast is visible (or finishing its 160ms reverse
/// exit animation). Unmounting it on exit removes its `MediaQuery.viewInsetsOf` dependency via
/// `Element.deactivate()`, eliminating permanent 120Hz root-overlay rebuilds during keyboard motion!
class _ToastPositionedHost extends StatefulWidget {
  const _ToastPositionedHost({
    required this.visible,
    required this.tier,
    required this.bottomOffset,
    required this.includeKeyboardInset,
    this.anchorTop = false,
    this.suppressExitSlide = false,
    required this.onExited,
    required this.child,
  });

  final bool visible;
  final GrassBagGlassTier tier;
  final double bottomOffset;
  final bool includeKeyboardInset;
  final bool anchorTop;
  final bool suppressExitSlide;
  final VoidCallback onExited;
  final Widget child;

  @override
  State<_ToastPositionedHost> createState() => _ToastPositionedHostState();
}

class _ToastPositionedHostState extends State<_ToastPositionedHost>
    with SingleTickerProviderStateMixin {
  late final AnimationController _enterCtrl;
  late final CurvedAnimation _curved;
  late final Animation<Offset> _slide;
  late final Animation<Offset> _topSlide;
  bool _didInitialAnimate = false;

  @override
  void initState() {
    super.initState();
    _enterCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
      reverseDuration: const Duration(milliseconds: 160),
    )..addStatusListener((status) {
        if (status == AnimationStatus.dismissed && !widget.visible) {
          widget.onExited();
        }
      });
    _curved = CurvedAnimation(
      parent: _enterCtrl,
      curve: const Cubic(0.22, 1.0, 0.36, 1.0),
      reverseCurve: Curves.easeInCubic,
    );
    _slide = Tween<Offset>(begin: const Offset(0, 0.24), end: Offset.zero).animate(_curved);
    _topSlide = Tween<Offset>(begin: const Offset(0, -0.24), end: Offset.zero).animate(_curved);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_didInitialAnimate) {
      _didInitialAnimate = true;
      if (widget.visible) {
        if (GrassBagMotion.reduceMotion(context)) {
          _enterCtrl.value = 1.0;
        } else {
          _enterCtrl.forward();
        }
      }
    }
  }

  @override
  void didUpdateWidget(covariant _ToastPositionedHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    final reduceMotion = mounted && GrassBagMotion.reduceMotion(context);
    if (widget.visible && !oldWidget.visible) {
      if (reduceMotion) {
        _enterCtrl.value = 1.0;
      } else {
        _enterCtrl.forward();
      }
    } else if (!widget.visible && oldWidget.visible) {
      if (reduceMotion) {
        _enterCtrl.value = 0.0;
        widget.onExited();
      } else {
        _enterCtrl.reverse();
      }
    }
  }

  @override
  void dispose() {
    _curved.dispose();
    _enterCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final kbInset = widget.includeKeyboardInset
        ? MediaQuery.viewInsetsOf(context).bottom
        : 0.0;
    final viewPad = MediaQuery.viewPaddingOf(context);
    final viewBot = viewPad.bottom;
    final effectiveKb = kbInset > viewBot ? (kbInset - viewBot) : 0.0;
    final safeBottom = widget.bottomOffset <= 40.0
        ? widget.bottomOffset + viewBot
        : math.max(widget.bottomOffset, viewBot + 24.0);
    final screenH = MediaQuery.sizeOf(context).height;
    final maxLift = math.max(0.0, screenH - viewPad.top - 124.0 - safeBottom);
    final clampedKb = effectiveKb.clamp(0.0, maxLift);
    final reduceMotion = GrassBagMotion.reduceMotion(context);
    final alignment = widget.anchorTop ? Alignment.topCenter : Alignment.bottomCenter;
    final skipSlide = reduceMotion || (widget.suppressExitSlide && !widget.visible);
    final motionChild = skipSlide
        ? GrassBagMaterializeTransition(
            animation: _enterCtrl,
            tier: widget.tier,
            alignment: alignment,
            scaleFrom: 1.0,
            contentSigma: 0.0,
            child: widget.child,
          )
        : SlideTransition(
            position: widget.anchorTop ? _topSlide : _slide,
            child: GrassBagMaterializeTransition(
              animation: _enterCtrl,
              tier: widget.tier,
              alignment: alignment,
              scaleFrom: 0.94,
              contentSigma: 0.0,
              child: widget.child,
            ),
          );
    if (widget.anchorTop) {
      return AnimatedPositioned(
        key: const ValueKey('toast-anchor-top'),
        duration: GrassBagMotion.duration(context, const Duration(milliseconds: 220)),
        curve: Curves.easeOutCubic,
        left: 16,
        right: 16,
        top: viewPad.top + 12.0,
        child: IgnorePointer(
          ignoring: !widget.visible,
          child: motionChild,
        ),
      );
    }
    return AnimatedPositioned(
      key: const ValueKey('toast-anchor-bottom'),
      duration: GrassBagMotion.duration(context, const Duration(milliseconds: 220)),
      curve: Curves.easeOutCubic,
      left: 16,
      right: 16,
      bottom: safeBottom,
      child: Transform.translate(
        offset: Offset(0, -clampedKb),
        child: IgnorePointer(
          ignoring: !widget.visible,
          child: motionChild,
        ),
      ),
    );
  }
}

/// Authentic Apple iOS 27 centered Liquid Glass confirmation dialog modeled directly on
/// `UIAlertController` / `GlassAlertPlatter`:
/// - `320pt` crystal continuous superellipse (`borderRadius: 34`) with real Impeller spherical
///   refraction & airy bokeh translucency (ZERO milky white slab, ZERO fat white wireframe outline!)
/// - Clean leading-aligned SF-calibrated typography (`17.5pt w600` title + subtle inline glyph +
///   `14.5pt` secondary message) with native `24pt` horizontal & `22pt` top breathing room
/// - Native `48pt` flat borderless iOS 27 filled capsule buttons (`_UIAlertControllerFilledBackgroundView`),
///   automatically stacking vertically when labels exceed a single side-by-side line.
bool isCenteredFormSheetOrDesktopDialog(Size sz) {
  if (GrassBagAppleNativeUi.isMacOs) return true;
  if (sz.shortestSide >= 600 && sz.height >= 480) return true;
  return sz.width >= 840 && sz.height >= 520;
}

class _GrassBagConfirmationRoute extends RawDialogRoute<bool> {
  _GrassBagConfirmationRoute({
    required this.exposeBarrierSemantics,
    required super.pageBuilder,
    required super.barrierLabel,
    required super.barrierColor,
    required super.transitionDuration,
    required super.transitionBuilder,
  }) : super(barrierDismissible: true);

  final bool exposeBarrierSemantics;

  // Android already has a visible, accessible Cancel button. The full-screen
  // scrim still receives physical taps but must not become a second action.
  @override
  bool get semanticsDismissible => exposeBarrierSemantics;
}

Future<bool> showGrassBagConfirmDialog(
  BuildContext context, {
  required String title,
  required String message,
  String cancelLabel = '取消',
  required String confirmLabel,
  bool isDestructive = false,
  IconData? icon,
}) async {
  final t = GrassBagTokens.of(context);
  GrassBagGlassTier tier;
  try {
    tier = ProviderScope.containerOf(context, listen: false).read(appProvider).glassTier;
  } catch (_) {
    tier = resolveAmbientGlassTier(context);
  }
  final badgeIcon = icon ??
      (isDestructive
          ? CupertinoIcons.exclamationmark_shield_fill
          : CupertinoIcons.shield_lefthalf_fill);
  final transitionDuration = GrassBagMotion.duration(
    context,
    const Duration(milliseconds: 220),
    reduced: const Duration(milliseconds: 80),
  );
  if (GrassBagAppleNativeUi.shouldUseNativeControls(context)) {
    final nativeChoice = await GrassBagNativeBridge.instance.showAppleNativeConfirmDialog(
      title: title,
      message: message,
      cancelLabel: cancelLabel,
      confirmLabel: confirmLabel,
      isDestructive: isDestructive,
      sfSymbol: GrassBagAppleNativeUi.cupertinoIconToSfSymbol(badgeIcon),
    );
    if (nativeChoice != null) return nativeChoice;
    if (!context.mounted) return false;
  }
  final androidActions = !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  HapticFeedback.mediumImpact();
  _grassBagOpenSheetDepth.value++;
  try {
    final route = _GrassBagConfirmationRoute(
      exposeBarrierSemantics: !androidActions,
      barrierLabel: cancelLabel,
      // Measured iOS 26 / iOS 27 native UIAlertController barrier dimming
      barrierColor: t.isDark ? const Color(0x77000000) : const Color(0x35000000),
      transitionDuration: transitionDuration,
      pageBuilder: (dialogCtx, animation, secondaryAnimation) {
        final dt = GrassBagTokens.of(dialogCtx);
        final effectiveTier = resolveEffectiveGlassTier(dialogCtx, tier);
        final isSolid = effectiveTier == GrassBagGlassTier.solid;
        final dialogBadgeColor = isDestructive
            ? (dt.isDark ? const Color(0xFFFF5C56) : const Color(0xFFFF3B30))
            : dt.primary;
        final kbBottom = MediaQuery.viewInsetsOf(dialogCtx).bottom;
        final availH = math.max(200.0, MediaQuery.sizeOf(dialogCtx).height - kbBottom);
        final maxDialogH = (availH * 0.78).clamp(200.0, 560.0);
        final reduceMotion = GrassBagMotion.reduceMotion(dialogCtx);

        Widget buildActionCapsule({
          required String label,
          required Color background,
          required Color foreground,
          required FontWeight fontWeight,
          required VoidCallback onTap,
          VoidCallback? hapticAction,
        }) {
          void activate() {
            (hapticAction ?? GrassBagHaptics.selection)();
            onTap();
          }

          return Semantics(
            button: true,
            label: label,
            container: androidActions,
            // On Android both the label above and the painted Text would
            // otherwise be announced. Route both input paths to one action.
            excludeSemantics: androidActions,
            onTap: androidActions ? activate : null,
            child: GrassBagSpringTap(
              onTap: activate,
              pressedScale: 0.965,
              enablePointerGlow: false,
              haptic: false,
              child: Container(
                constraints: const BoxConstraints(minHeight: 48),
                alignment: Alignment.center,
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                decoration: ShapeDecoration(
                  color: background,
                  shape: const StadiumBorder(),
                ),
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: fontWeight,
                    letterSpacing: -0.2,
                    color: foreground,
                  ),
                ),
              ),
            ),
          );
        }

        final cancelFill = isSolid
            ? (dt.isDark
                ? Colors.white.withValues(alpha: 0.12)
                : Colors.black.withValues(alpha: 0.07))
            : (dt.isDark
                ? Colors.white.withValues(alpha: 0.12)
                : Colors.black.withValues(alpha: 0.08));
        final confirmFill = isDestructive
            ? (dt.isDark
                ? const Color(0xFFE54842).withValues(alpha: isSolid ? 1.0 : 0.92)
                : const Color(0xFFFF3B30).withValues(alpha: isSolid ? 1.0 : 0.92))
            : dt.primary.withValues(alpha: isSolid ? 1.0 : 0.92);
        final confirmFg = isDestructive ? Colors.white : dt.onPrimary;

        return Padding(
          padding: EdgeInsets.only(bottom: kbBottom),
          child: Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: 320, maxHeight: maxDialogH),
                // Let GrassBagMaterializeTransition own scaleFrom directly so LiquidGlassSelfScaleScope
                // freezes backdrop UVs cleanly during enter/exit (zero UV snap, zero content blur!).
                child: GrassBagMaterializeTransition(
                  animation: animation,
                  tier: effectiveTier,
                  scaleFrom: reduceMotion ? 1.0 : 0.94,
                  contentSigma: 0.0,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () {},
                    child: Material(
                      type: MaterialType.transparency,
                      child: GrassBagGlass(
                      tier: effectiveTier,
                      borderRadius: 34,
                      elevated: true,
                      interactiveGlow: false,
                      useSheetSettings: true,
                      isDialog: true,
                      clipBehavior: Clip.antiAlias,
                      padding: EdgeInsets.zero,
                      child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Flexible(
                              child: SingleChildScrollView(
                                physics: const BouncingScrollPhysics(),
                                padding: const EdgeInsets.fromLTRB(22, 20, 22, 4),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Container(
                                          width: 30,
                                          height: 30,
                                          margin: const EdgeInsets.only(top: 1),
                                          alignment: Alignment.center,
                                          decoration: ShapeDecoration(
                                            color: dialogBadgeColor.withValues(
                                              alpha: dt.isDark ? 0.20 : 0.12,
                                            ),
                                            shape: RoundedSuperellipseBorder(
                                              borderRadius: BorderRadius.circular(9.5),
                                            ),
                                          ),
                                          child: Icon(
                                            badgeIcon,
                                            size: 16.5,
                                            color: dialogBadgeColor,
                                          ),
                                        ),
                                        const SizedBox(width: 11),
                                        Expanded(
                                          child: Padding(
                                            padding: const EdgeInsets.only(top: 3),
                                            child: Text(
                                              title,
                                              style: TextStyle(
                                                fontSize: 17,
                                                fontWeight: FontWeight.w600,
                                                letterSpacing: -0.35,
                                                height: 1.28,
                                                color: dt.text,
                                              ),
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                    if (message.trim().isNotEmpty) ...[
                                      const SizedBox(height: 10),
                                      Text(
                                        message,
                                        style: TextStyle(
                                          fontSize: 14.2,
                                          height: 1.48,
                                          color: dt.text2,
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            ),
                            Padding(
                              padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
                              child: LayoutBuilder(
                                builder: (btnCtx, constraints) {
                                  final labelMaxW = (constraints.maxWidth - 8) / 2 - 32;
                                  final scaler = MediaQuery.textScalerOf(btnCtx);
                                  final dir = Directionality.of(btnCtx);
                                  bool fits(String txt, FontWeight w) {
                                    final tp = TextPainter(
                                      text: TextSpan(
                                        text: txt,
                                        style: TextStyle(
                                          fontSize: 16,
                                          fontWeight: w,
                                          letterSpacing: -0.2,
                                        ),
                                      ),
                                      maxLines: 1,
                                      textDirection: dir,
                                      textScaler: scaler,
                                    )..layout();
                                    final ok = tp.width <= labelMaxW;
                                    tp.dispose();
                                    return ok;
                                  }

                                  final sideBySide = fits(cancelLabel, FontWeight.w500) &&
                                      fits(confirmLabel, FontWeight.w600);
                                  final cancelBtn = buildActionCapsule(
                                    label: cancelLabel,
                                    background: cancelFill,
                                    foreground: dt.text,
                                    fontWeight: FontWeight.w500,
                                    hapticAction: GrassBagHaptics.selection,
                                    onTap: () => Navigator.of(dialogCtx).pop(false),
                                  );
                                  final confirmBtn = buildActionCapsule(
                                    label: confirmLabel,
                                    background: confirmFill,
                                    foreground: confirmFg,
                                    fontWeight: FontWeight.w600,
                                    hapticAction: isDestructive
                                        ? GrassBagHaptics.destructive
                                        : GrassBagHaptics.confirm,
                                    onTap: () => Navigator.of(dialogCtx).pop(true),
                                  );
                                  if (sideBySide) {
                                    return Row(
                                      children: [
                                        Expanded(child: cancelBtn),
                                        const SizedBox(width: 8),
                                        Expanded(child: confirmBtn),
                                      ],
                                    );
                                  }
                                  return Column(
                                    mainAxisSize: MainAxisSize.min,
                                    crossAxisAlignment: CrossAxisAlignment.stretch,
                                    children: [
                                      confirmBtn,
                                      const SizedBox(height: 8),
                                      cancelBtn,
                                    ],
                                  );
                                },
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
      transitionBuilder: (_, __, ___, child) => child,
    );
    final result = await Navigator.of(context, rootNavigator: true).push<bool>(route);
    return result == true;
  } finally {
    _grassBagOpenSheetDepth.value = math.max(0, _grassBagOpenSheetDepth.value - 1);
  }
}

/// Presents a true pixel-accurate intrinsic content-height Apple iOS 26 floating Liquid Glass
/// Sheet with EXACT concentric `16px` left / right / bottom inset (`32pt` outer radius ->
/// `16pt` inner radius) — ZERO wasted empty bottom whitespace on Phone, Tablet, and Desktop!
/// Automatically caps width to `440dp` centered on wide screens, supports smooth spring
/// swipe-down-to-dismiss, and scrolls cleanly only when content exceeds 82% of viewport height.
Future<T?> showGrassBagSheet<T>(
  BuildContext context, {
  required String title,
  String? subtitle,
  IconData? icon,
  Color? iconColor,
  required WidgetBuilder bodyBuilder,
  double? preferredHeight,
  bool expandable = false,
  bool initialExpanded = false,
  bool wideLayout = false,
  bool scrollableBody = true,
  bool shrinkWrapBody = false,
  bool compactChrome = false,
  bool androidReadableSurface = false,
  GlassMorphAnchor? morphFrom,
  Rect? morphFromRect,
  Future<bool> Function()? onWillDismiss,
}) async {
  final t = GrassBagTokens.of(context);
  final reduceMotion = GrassBagMotion.reduceMotion(context);
  final scrimColor = compactChrome
      ? (t.isDark ? const Color(0x43080C14) : const Color(0x29121E2D))
      : (t.isDark ? const Color(0x82080C14) : const Color(0x46121E2D));

  HapticFeedback.selectionClick();
  _grassBagOpenSheetDepth.value++;
  try {
    return await showGeneralDialog<T>(
      context: context,
      barrierDismissible: false,
      barrierLabel: '关闭',
      barrierColor: Colors.transparent,
      transitionDuration:
          reduceMotion ? const Duration(milliseconds: 110) : const Duration(milliseconds: 260),
      transitionBuilder: (ctx, anim, _, child) {
        final sz = MediaQuery.sizeOf(ctx);
        final isDesktopDialog = isCenteredFormSheetOrDesktopDialog(sz);
        final Alignment? morphAlignment = morphFromRect != null && sz.width > 0 && sz.height > 0
            ? Alignment(
                ((morphFromRect.center.dx / sz.width) * 2.0 - 1.0).clamp(-0.85, 0.85),
                ((morphFromRect.center.dy / sz.height) * 2.0 - 1.0).clamp(-0.85, 0.85),
              )
            : null;
        return Consumer(
          builder: (cCtx, ref, _) {
            final glassSlice = ref.watch(
              appProvider.select((s) => (s.glassTier, s.effectiveThermalReliefLevel)),
            );
            final liveTier = resolveEffectiveGlassTier(cCtx, glassSlice.$1);
            return _GrassBagSheetRouteTransition(
              animation: anim,
              isDesktopDialog: isDesktopDialog,
              tier: liveTier,
              scrimColor: scrimColor,
              alignment: morphAlignment ?? Alignment.center,
              child: child,
            );
          },
        );
      },
      pageBuilder: (dialogCtx, _, __) {
        return Consumer(
          builder: (cCtx, ref, _) {
            final glassSlice = ref.watch(
              appProvider.select((s) => (s.glassTier, s.effectiveThermalReliefLevel)),
            );
            final liveTier = resolveEffectiveGlassTier(cCtx, glassSlice.$1);
            return _IntrinsicLiquidGlassSheet(
              title: title,
              subtitle: subtitle,
              icon: icon,
              iconColor: iconColor,
              tier: liveTier,
              preferredHeight: preferredHeight,
              expandable: expandable,
              initialExpanded: initialExpanded,
              wideLayout: wideLayout,
              scrollableBody: scrollableBody,
              shrinkWrapBody: shrinkWrapBody,
              compactChrome: compactChrome,
              androidReadableSurface: androidReadableSurface,
              onWillDismiss: onWillDismiss,
              bodyBuilder: bodyBuilder,
            );
          },
        );
      },
    );
  } finally {
    final nextDepth = _grassBagOpenSheetDepth.value - 1;
    _grassBagOpenSheetDepth.value = nextDepth < 0 ? 0 : nextDepth;
  }
}

class _SheetDragProgressScope extends InheritedWidget {
  const _SheetDragProgressScope({
    required this.progressNotifier,
    required this.dismissedByDragNotifier,
    required super.child,
  });

  final ValueNotifier<double> progressNotifier;
  final ValueNotifier<bool> dismissedByDragNotifier;

  static ValueNotifier<double>? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_SheetDragProgressScope>()?.progressNotifier;

  static ValueNotifier<bool>? maybeDismissedByDragOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_SheetDragProgressScope>()?.dismissedByDragNotifier;

  @override
  bool updateShouldNotify(_SheetDragProgressScope oldWidget) =>
      !identical(progressNotifier, oldWidget.progressNotifier) ||
      !identical(dismissedByDragNotifier, oldWidget.dismissedByDragNotifier);
}

class _IntrinsicLiquidGlassSheet extends StatefulWidget {
  const _IntrinsicLiquidGlassSheet({
    required this.title,
    required this.subtitle,
    this.icon,
    this.iconColor,
    required this.tier,
    required this.bodyBuilder,
    this.preferredHeight,
    this.expandable = false,
    this.initialExpanded = false,
    this.wideLayout = false,
    this.scrollableBody = true,
    this.shrinkWrapBody = false,
    this.compactChrome = false,
    this.androidReadableSurface = false,
    this.onWillDismiss,
  });

  final String title;
  final String? subtitle;
  final IconData? icon;
  final Color? iconColor;
  final GrassBagGlassTier tier;
  final WidgetBuilder bodyBuilder;
  final double? preferredHeight;
  final bool expandable;
  final bool initialExpanded;
  final bool wideLayout;
  final bool scrollableBody;
  final bool shrinkWrapBody;
  // Smaller chrome for frequent, short lists; route, motion and keyboard stay shared.
  final bool compactChrome;
  final bool androidReadableSurface;
  final Future<bool> Function()? onWillDismiss;

  @override
  State<_IntrinsicLiquidGlassSheet> createState() => _IntrinsicLiquidGlassSheetState();
}

class _IntrinsicLiquidGlassSheetState extends State<_IntrinsicLiquidGlassSheet>
    with SingleTickerProviderStateMixin {
  late final SingleSpringController _dragSpring;
  final ScrollController _bodyScrollCtrl = ScrollController();
  final ValueNotifier<double> _topFadeNotifier = ValueNotifier<double>(0.0);
  final ValueNotifier<bool> _draggingNotifier = ValueNotifier<bool>(false);
  ValueNotifier<double>? _routeDragProgress;
  ValueNotifier<bool>? _routeDismissedByDrag;
  bool _dragging = false;
  bool _bodyScrollStartedAtTop = true;
  bool _dismissing = false;
  bool _crossedExpandTick = false;
  bool _crossedDismissTick = false;
  bool _countedAsExpanded = false;
  late bool _expanded;
  bool _confirmingDismiss = false;

  void _syncExpandedDepth(bool nextExpanded) {
    if (_countedAsExpanded == nextExpanded) return;
    _countedAsExpanded = nextExpanded;
    final delta = nextExpanded ? 1 : -1;
    void applyDelta() {
      _grassBagExpandedSheetDepth.value = math.max(
        0,
        _grassBagExpandedSheetDepth.value + delta,
      );
    }

    final phase = WidgetsBinding.instance.schedulerPhase;
    if (phase == SchedulerPhase.persistentCallbacks ||
        phase == SchedulerPhase.midFrameMicrotasks) {
      WidgetsBinding.instance.addPostFrameCallback((_) => applyDelta());
    } else {
      applyDelta();
    }
  }

  Future<void> _requestDismiss({double flingVelocity = 0.0, bool fromDrag = false}) async {
    if (_dismissing || _confirmingDismiss) return;
    final guard = widget.onWillDismiss;
    if (guard != null) {
      _confirmingDismiss = true;
      bool allowed = true;
      try {
        allowed = await guard();
      } finally {
        _confirmingDismiss = false;
      }
      if (!mounted) return;
      if (!allowed) {
        // Never replay a stale downward fling velocity after an async dialog rejects dismiss!
        if (GrassBagMotion.reduceMotion(context)) {
          _dragSpring.setValue(0.0);
        } else {
          _dragSpring.animateTo(0.0, fromVelocity: 0.0);
        }
        return;
      }
    }
    _dismissing = true;
    // Hand off exit motion cleanly to `_dragSpring` when dismissed via swipe fling so it never
    // compounds doubly with the route's `_sheetSlide` reverse transition!
    if (fromDrag && mounted && !GrassBagMotion.reduceMotion(context)) {
      _routeDismissedByDrag?.value = true;
      final targetOffscreen = math.max(_dragSpring.value + 320.0, MediaQuery.sizeOf(context).height * 0.72);
      _dragSpring.animateTo(
        targetOffscreen,
        fromVelocity: math.max(flingVelocity, 420.0),
      );
    }
    Navigator.of(context).pop();
  }

  @override
  void initState() {
    super.initState();
    _expanded = widget.initialExpanded && widget.expandable;
    if (_expanded) {
      _syncExpandedDepth(true);
    }
    _dragSpring = SingleSpringController(
      vsync: this,
      spring: GrassBagMotion.sheetSpring,
      initialValue: 0.0,
    )..addListener(_syncDragBarrierProgress);
    _bodyScrollCtrl.addListener(_onBodyScroll);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _routeDragProgress = _SheetDragProgressScope.maybeOf(context);
    _routeDismissedByDrag = _SheetDragProgressScope.maybeDismissedByDragOf(context);
  }

  void _syncDragBarrierProgress() {
    final n = _routeDragProgress;
    if (!mounted || n == null) return;
    final next = (_dragSpring.value / 280.0).clamp(0.0, 1.0);
    if ((n.value - next).abs() > 0.015 || (next == 0.0 && n.value != 0.0)) {
      n.value = next;
    }
  }

  void _onBodyScroll() {
    if (!_bodyScrollCtrl.hasClients) return;
    final next = (_bodyScrollCtrl.offset / 14.0).clamp(0.0, 1.0);
    final prev = _topFadeNotifier.value;
    if ((next - prev).abs() > 0.03 || (next == 0.0 && prev != 0.0) || (next == 1.0 && prev != 1.0)) {
      _topFadeNotifier.value = next;
    }
  }

  @override
  void dispose() {
    _syncExpandedDepth(false);
    _dragSpring.removeListener(_syncDragBarrierProgress);
    _bodyScrollCtrl.removeListener(_onBodyScroll);
    _bodyScrollCtrl.dispose();
    _topFadeNotifier.dispose();
    _draggingNotifier.dispose();
    _dragSpring.dispose();
    super.dispose();
  }

  void _toggleExpanded() {
    if (!widget.expandable) return;
    GrassBagHaptics.selection();
    final next = !_expanded;
    _syncExpandedDepth(next);
    setState(() => _expanded = next);
  }

  void _onDragStart(DragStartDetails _) {
    if (_dismissing) return;
    _dragging = true;
    _crossedExpandTick = false;
    _crossedDismissTick = false;
    _draggingNotifier.value = true;
  }

  void _onDragUpdate(DragUpdateDetails d) {
    if (!_dragging || _dismissing) return;
    final cur = _dragSpring.value;
    final delta = d.delta.dy;
    // Rubber-band resistance on incremental upward delta only (never multiply accumulated
    // position by 0.18 on every frame, which caused rapid upward jitter).
    final next = (cur < 0 || (cur == 0 && delta < 0))
        ? (cur + delta * 0.42).clamp(-46.0, 0.0)
        : math.max(0.0, cur + delta);
    _dragSpring.setValue(next);
    if (widget.expandable && !_expanded) {
      final pastExpand = next < -22.0;
      if (pastExpand && !_crossedExpandTick) {
        _crossedExpandTick = true;
        GrassBagHaptics.selection();
      } else if (!pastExpand && _crossedExpandTick) {
        _crossedExpandTick = false;
      }
    }
    final dismissThreshold = (widget.expandable && _expanded) ? 56.0 : 72.0;
    final pastDismiss = next > dismissThreshold;
    if (pastDismiss && !_crossedDismissTick) {
      _crossedDismissTick = true;
      GrassBagHaptics.selection();
    } else if (!pastDismiss && _crossedDismissTick) {
      _crossedDismissTick = false;
    }
  }

  void _onDragEnd(DragEndDetails d) {
    if (!_dragging || _dismissing) return;
    _dragging = false;
    _draggingNotifier.value = false;
    final vel = d.primaryVelocity ?? 0.0;
    final reduceMotion = GrassBagMotion.reduceMotion(context);
    void settleToZero() {
      if (reduceMotion) {
        _dragSpring.setValue(0.0);
      } else {
        _dragSpring.animateTo(0.0, fromVelocity: vel);
      }
    }

    if (widget.expandable && !_expanded && (_dragSpring.value < -22.0 || vel < -520.0)) {
      settleToZero();
      _toggleExpanded();
      return;
    }
    if (widget.expandable &&
        _expanded &&
        !widget.initialExpanded &&
        _dragSpring.value <= 156.0 &&
        vel <= 1050.0 &&
        (_dragSpring.value > 56.0 || vel > 460.0)) {
      settleToZero();
      _toggleExpanded();
      return;
    }
    if (_dragSpring.value > 72.0 || vel > 520.0) {
      unawaited(_requestDismiss(flingVelocity: vel, fromDrag: true));
    } else {
      settleToZero();
    }
  }

  void _onDragCancel() {
    if (_dismissing) return;
    _dragging = false;
    _draggingNotifier.value = false;
    if (GrassBagMotion.reduceMotion(context)) {
      _dragSpring.setValue(0.0);
    } else {
      _dragSpring.animateTo(0.0);
    }
  }

  bool _handleBodyScrollNotification(ScrollNotification n, bool isDesktopDialog) {
    if (isDesktopDialog ||
        _dismissing ||
        n.depth != 0 ||
        n.metrics.axis != Axis.vertical) {
      return false;
    }
    if (n is ScrollStartNotification) {
      _bodyScrollStartedAtTop = n.metrics.pixels <= 1.0;
    } else if (n is OverscrollNotification &&
        n.overscroll < 0 &&
        n.dragDetails != null &&
        (_bodyScrollStartedAtTop || _dragging)) {
      if (!_dragging) {
        _dragging = true;
        _draggingNotifier.value = true;
      }
      _dragSpring.setValue(math.max(0.0, _dragSpring.value - n.overscroll));
    } else if (n is ScrollUpdateNotification &&
        n.dragDetails != null &&
        n.metrics.pixels <= 0.0 &&
        (_bodyScrollStartedAtTop || _dragging) &&
        (n.dragDetails!.delta.dy > 0 || _dragging)) {
      if (!_dragging && n.dragDetails!.delta.dy > 0) {
        _dragging = true;
        _draggingNotifier.value = true;
      }
      if (_dragging) {
        final next = math.max(0.0, _dragSpring.value + n.dragDetails!.delta.dy);
        _dragSpring.setValue(next);
      }
    } else if (n is ScrollEndNotification) {
      _bodyScrollStartedAtTop = n.metrics.pixels <= 1.0;
      if (_dragging) {
        final vel = n.dragDetails?.primaryVelocity ?? 0.0;
        _onDragEnd(DragEndDetails(
          velocity: Velocity(pixelsPerSecond: Offset(0, vel)),
          primaryVelocity: vel,
        ));
      }
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final size = MediaQuery.sizeOf(context);
    final viewPad = MediaQuery.viewPaddingOf(context);
    final isDesktopDialog = isCenteredFormSheetOrDesktopDialog(size);

    // Hoist heavy bodyBuilder OUTSIDE MediaQuery.viewInsetsOf so 120Hz keyboard frames
    // NEVER rebuild SchemasteryForm, ModelConfig, or long option lists inside the sheet!
    // Wrap in an opaque tap catcher so blank padding/gaps inside the sheet NEVER leak
    // through to the modal dismiss barrier underneath!
    final sheetCard = GestureDetector(
      behavior: HitTestBehavior.opaque,
      // Catch blank taps without making the entire heading an accessibility
      // button. The close control needs one separate, truthful target.
      excludeFromSemantics: widget.androidReadableSurface,
      onTap: () {},
      child: GrassBagGlass(
      tier: widget.tier,
      borderRadius: widget.compactChrome ? 23 : 32,
      elevated: !widget.compactChrome,
      interactiveGlow: false,
      useSheetSettings: true,
      androidForegroundLegibility: widget.androidReadableSurface,
      clipBehavior: Clip.antiAlias,
      padding: widget.compactChrome
          ? const EdgeInsets.fromLTRB(12, 2, 12, 8)
          : EdgeInsets.fromLTRB(16, isDesktopDialog ? 14 : 7, 16, 14),
      child: Material(
        type: MaterialType.transparency,
        child: Column(
          mainAxisSize:
              (widget.scrollableBody || widget.shrinkWrapBody) ? MainAxisSize.min : MainAxisSize.max,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onVerticalDragStart: isDesktopDialog ? null : _onDragStart,
              onVerticalDragUpdate: isDesktopDialog ? null : _onDragUpdate,
              onVerticalDragEnd: isDesktopDialog ? null : _onDragEnd,
              onVerticalDragCancel: isDesktopDialog ? null : _onDragCancel,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (!isDesktopDialog && !widget.compactChrome) ...[
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onDoubleTap: widget.expandable ? _toggleExpanded : null,
                      child: Padding(
                        padding: const EdgeInsets.only(top: 1, bottom: 7),
                        child: Center(
                          child: ListenableBuilder(
                            listenable: Listenable.merge([_draggingNotifier, _dragSpring]),
                            builder: (_, __) {
                              final dragging = _draggingNotifier.value;
                              final pull = (_dragSpring.value.abs() / 72.0).clamp(0.0, 1.0);
                              final w = dragging ? (42.0 + 10.0 * pull) : (36.0 + 12.0 * pull);
                              final boost = dragging ? (0.35 + 0.65 * pull) : (0.5 * pull);
                              return Container(
                                width: w,
                                height: 3.5,
                                decoration: BoxDecoration(
                                  gradient: LinearGradient(
                                    begin: Alignment.topCenter,
                                    end: Alignment.bottomCenter,
                                    colors: t.isDark
                                        ? [
                                            Colors.white.withValues(alpha: 0.36 + 0.32 * boost),
                                            Colors.white.withValues(alpha: 0.18 + 0.20 * boost),
                                          ]
                                        : [
                                            Colors.black.withValues(alpha: 0.21 + 0.18 * boost),
                                            Colors.black.withValues(alpha: 0.12 + 0.12 * boost),
                                          ],
                                  ),
                                  borderRadius: BorderRadius.circular(99),
                                ),
                              );
                            },
                          ),
                        ),
                      ),
                    ),
                  ],
                  if (widget.androidReadableSurface)
                    _AndroidReadableSheetHeader(
                      title: widget.title,
                      subtitle: widget.subtitle,
                      icon: widget.icon,
                      iconColor: widget.iconColor,
                      onClose: () => unawaited(_requestDismiss()),
                    )
                  else if (widget.compactChrome)
                    Row(
                      key: const ValueKey('compact-sheet-header'),
                      children: [
                        const SizedBox(width: 6),
                        Expanded(
                          child: Semantics(
                            header: true,
                            child: Text(
                              widget.title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w600,
                                color: t.text,
                              ),
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: '关闭',
                          constraints: const BoxConstraints.tightFor(width: 48, height: 48),
                          icon: GrassBagFresnelGlassSurface(
                            isCircle: true,
                            innerWell: true,
                            width: 28,
                            height: 28,
                            alignment: Alignment.center,
                            child: Icon(CupertinoIcons.xmark, size: 12.5, color: t.text2),
                          ),
                          onPressed: () => unawaited(_requestDismiss()),
                        ),
                      ],
                    )
                  else
                  Builder(
                    builder: (hdrCtx) {
                      final metrics = GrassBagSheetMetrics.maybeOf(hdrCtx);
                      final kbT = isDesktopDialog
                          ? 0.0
                          : (metrics?.keyboardProgress ??
                              ((metrics?.keyboardVisible ?? false) ? 1.0 : 0.0));
                      final keepFactor = (1.0 - kbT).clamp(0.0, 1.0);
                      return Padding(
                        padding: EdgeInsets.fromLTRB(
                          4,
                          2.0 * keepFactor,
                          0,
                          6.0 + 4.0 * keepFactor,
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            if (widget.icon != null && keepFactor > 0.01)
                              ClipRect(
                                child: Align(
                                  alignment: Alignment.centerLeft,
                                  widthFactor: keepFactor,
                                  heightFactor: math.max(0.75, keepFactor),
                                  child: GrassBagControlledOpacity(
                                    opacity: keepFactor,
                                    child: Padding(
                                      padding: const EdgeInsets.only(right: 10),
                                      child: GrassBagSquircleIcon(
                                        icon: widget.icon!,
                                        color: widget.iconColor ?? t.primary,
                                        size: 34,
                                        iconSize: 16.5,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            Expanded(
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onDoubleTap: widget.expandable ? _toggleExpanded : null,
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                      widget.title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 16.0 + 1.5 * keepFactor,
                                        fontWeight: FontWeight.w700,
                                        letterSpacing: -0.35,
                                        color: t.text,
                                      ),
                                    ),
                                    if (keepFactor > 0.01 &&
                                        widget.subtitle != null &&
                                        widget.subtitle!.isNotEmpty)
                                      ClipRect(
                                        child: Align(
                                          alignment: Alignment.topLeft,
                                          heightFactor: keepFactor,
                                          child: GrassBagControlledOpacity(
                                            opacity: keepFactor,
                                            child: Padding(
                                              padding: const EdgeInsets.only(top: 2.5),
                                              child: Text(
                                                widget.subtitle!,
                                                maxLines: 2,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 12.2,
                                                  height: 1.35,
                                                  color: t.text3,
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            ),
                            const SizedBox(width: 4),
                            if (widget.expandable) ...[
                              Tooltip(
                                message: _expanded ? '还原大小' : '展开全屏',
                                excludeFromSemantics: true,
                                child: Semantics(
                                  button: true,
                                  label: _expanded ? '还原大小' : '展开全屏',
                                  child: GrassBagSpringTap(
                                    onTap: _toggleExpanded,
                                    pressedScale: 0.88,
                                    isCircle: true,
                                    enablePointerGlow: false,
                                    haptic: false,
                                    minHitWidth: 44,
                                    minHitHeight: 44,
                                    child: SizedBox(
                                      width: 38,
                                      height: 38,
                                      child: Center(
                                        child: GrassBagFresnelGlassSurface(
                                          isCircle: true,
                                          innerWell: true,
                                          interactive: true,
                                          width: 31,
                                          height: 31,
                                          alignment: Alignment.center,
                                          child: AnimatedSwitcher(
                                            duration: GrassBagMotion.duration(
                                              context,
                                              const Duration(milliseconds: 190),
                                            ),
                                            switchInCurve: GrassBagMotion.nonOverlappingInCurve,
                                            switchOutCurve: GrassBagMotion.nonOverlappingOutCurve,
                                            transitionBuilder: (c, a) => FadeTransition(
                                              opacity: a,
                                              child: ScaleTransition(
                                                scale: Tween<double>(begin: 0.78, end: 1.0)
                                                    .animate(a),
                                                child: c,
                                              ),
                                            ),
                                            child: Icon(
                                              _expanded
                                                  ? CupertinoIcons.arrow_down_right_arrow_up_left
                                                  : CupertinoIcons.arrow_up_left_arrow_down_right,
                                              key: ValueKey(_expanded),
                                              size: 12.5,
                                              color: t.text2,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 4),
                            ],
                            Tooltip(
                              message: '关闭',
                              excludeFromSemantics: true,
                              child: Semantics(
                                button: true,
                                label: '关闭',
                                child: GrassBagSpringTap(
                                  onTap: () => unawaited(_requestDismiss()),
                                  pressedScale: 0.88,
                                  isCircle: true,
                                  enablePointerGlow: false,
                                  haptic: true,
                                  minHitWidth: 44,
                                  minHitHeight: 44,
                                  child: SizedBox(
                                    width: 38,
                                    height: 38,
                                    child: Center(
                                      child: GrassBagFresnelGlassSurface(
                                        isCircle: true,
                                        innerWell: true,
                                        interactive: true,
                                        width: 31,
                                        height: 31,
                                        alignment: Alignment.center,
                                        child: Icon(
                                          CupertinoIcons.xmark,
                                          size: 13,
                                          color: t.text2,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                  ],
                ),
              ),
              // In compact lists, a subtle hairline separates the pinned header.
              // Android readable sheets now share the concentric card language, so
              // they use the clean scroll-coupled hairline instead of a stark full rule.
              if (widget.compactChrome)
                Divider(height: 1, thickness: 0.65, color: t.sep)
              else if (widget.scrollableBody)
                ValueListenableBuilder<double>(
                  valueListenable: _topFadeNotifier,
                  builder: (_, p, __) => ColoredBox(
                    color: t.sep.withValues(alpha: t.sep.a * p),
                    child: const SizedBox(height: 0.5, width: double.infinity),
                  ),
                ),
              if (widget.scrollableBody)
                Flexible(
                  child: RepaintBoundary(
                    child: NotificationListener<ScrollNotification>(
                      onNotification: (n) => _handleBodyScrollNotification(n, isDesktopDialog),
                      child: SingleChildScrollView(
                        controller: _bodyScrollCtrl,
                        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.manual,
                        physics: isDesktopDialog
                            ? const BouncingScrollPhysics()
                            : const ClampingScrollPhysics(),
                        child: Builder(builder: widget.bodyBuilder),
                      ),
                    ),
                  ),
                )
              else if (widget.shrinkWrapBody)
                Flexible(
                  child: RepaintBoundary(
                    child: NotificationListener<ScrollNotification>(
                      onNotification: (n) => _handleBodyScrollNotification(n, isDesktopDialog),
                      child: Builder(builder: widget.bodyBuilder),
                    ),
                  ),
                )
              else
                Expanded(
                  child: RepaintBoundary(
                    child: NotificationListener<ScrollNotification>(
                      onNotification: (n) => _handleBodyScrollNotification(n, isDesktopDialog),
                      child: Builder(builder: widget.bodyBuilder),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );

    final framed = _SheetKeyboardFrame(
      size: size,
      viewPad: viewPad,
      isDesktopDialog: isDesktopDialog,
      expanded: _expanded,
      wideLayout: widget.wideLayout,
      preferredHeight: widget.preferredHeight,
      scrollableBody: widget.scrollableBody,
      compactChrome: widget.compactChrome,
      child: ListenableBuilder(
        listenable: _dragSpring,
        builder: (context, child) => Transform.translate(
          offset: Offset(0, _dragSpring.value),
          child: child,
        ),
        child: sheetCard,
      ),
    );
    return PopScope(
      canPop: widget.onWillDismiss == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_requestDismiss());
      },
      child: Focus(
        autofocus: GrassBagAppleNativeUi.isMacOs,
        onKeyEvent: (_, event) {
          if (event is KeyDownEvent) {
            if (event.logicalKey == LogicalKeyboardKey.escape) {
              unawaited(_requestDismiss());
              return KeyEventResult.handled;
            }
            if (event.logicalKey == LogicalKeyboardKey.keyW &&
                HardwareKeyboard.instance.isMetaPressed) {
              unawaited(_requestDismiss());
              return KeyEventResult.handled;
            }
          }
          return KeyEventResult.ignored;
        },
        child: Stack(
          fit: StackFit.expand,
          children: [
            Positioned.fill(
              child: Builder(
                builder: (scrimCtx) => GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  // A distinct close button represents this action to
                  // assistive tech. The full-screen scrim is touch-only.
                  excludeFromSemantics: widget.androidReadableSurface,
                  onTap: () {
                    // Stage 1: If an on-screen software keyboard is open, tapping outside the sheet
                    // unfocuses the keyboard first instead of destroying typed input!
                    if (MediaQuery.viewInsetsOf(scrimCtx).bottom > 16.0) {
                      FocusManager.instance.primaryFocus?.unfocus();
                      return;
                    }
                    unawaited(_requestDismiss());
                  },
                ),
              ),
            ),
            framed,
          ],
        ),
      ),
    );
  }
}

/// Stateful route transition for [showGrassBagSheet] owning & disposing its [CurvedAnimation]s
/// cleanly (zero listener leaks!) and giving desktop glass dialogs smooth optical materialization.
class _GrassBagSheetRouteTransition extends StatefulWidget {
  const _GrassBagSheetRouteTransition({
    required this.animation,
    required this.isDesktopDialog,
    required this.tier,
    required this.scrimColor,
    required this.child,
    this.alignment = Alignment.center,
  });

  final Animation<double> animation;
  final bool isDesktopDialog;
  final GrassBagGlassTier tier;
  final Color scrimColor;
  final Alignment alignment;
  final Widget child;

  @override
  State<_GrassBagSheetRouteTransition> createState() =>
      _GrassBagSheetRouteTransitionState();
}

class _GrassBagSheetRouteTransitionState
    extends State<_GrassBagSheetRouteTransition> {
  final ValueNotifier<double> _dragDismissProgress = ValueNotifier<double>(0.0);
  final ValueNotifier<bool> _dismissedByDrag = ValueNotifier<bool>(false);
  late CurvedAnimation _curve;
  late CurvedAnimation _dialogScaleCurve;
  late Animation<Offset> _sheetSlide;
  late Animation<Offset> _dialogSlide;
  late Animation<double> _dialogScale;

  void _initAnimations() {
    // Exact UiUi SheetPresentationController Curve 7 (mass=3, stiffness=1000, duration=0.5s)
    // for crisp critically damped Apple sheet glide!
    _curve = CurvedAnimation(
      parent: widget.animation,
      curve: UiUiGlassSprings.sheetCurve,
      reverseCurve: Curves.easeInCubic,
    );
    _dialogScaleCurve = CurvedAnimation(
      parent: widget.animation,
      curve: UiUiGlassSprings.morphEjectCurve,
      reverseCurve: UiUiGlassSprings.morphAbsorbCurve,
    );
    _sheetSlide = Tween<Offset>(
      begin: const Offset(0, 1.0),
      end: Offset.zero,
    ).animate(_curve);
    _dialogSlide = Tween<Offset>(
      begin: const Offset(0, 0.03),
      end: Offset.zero,
    ).animate(_curve);
    _dialogScale = Tween<double>(begin: 0.94, end: 1.0).animate(_dialogScaleCurve);
  }

  @override
  void initState() {
    super.initState();
    _initAnimations();
  }

  @override
  void didUpdateWidget(covariant _GrassBagSheetRouteTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.animation != widget.animation) {
      _curve.dispose();
      _dialogScaleCurve.dispose();
      _initAnimations();
    }
  }

  @override
  void dispose() {
    _dragDismissProgress.dispose();
    _dismissedByDrag.dispose();
    _curve.dispose();
    _dialogScaleCurve.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reduceMotion = GrassBagMotion.reduceMotion(context);
    final Widget transitionedChild;
    if (reduceMotion) {
      transitionedChild = GrassBagMaterializeTransition(
        animation: widget.animation,
        tier: widget.tier,
        alignment: widget.alignment,
        scaleFrom: 1.0,
        contentSigma: 0.0,
        child: widget.child,
      );
    } else if (!widget.isDesktopDialog) {
      transitionedChild = ValueListenableBuilder<bool>(
        valueListenable: _dismissedByDrag,
        child: widget.child,
        builder: (_, byDrag, child) {
          // Keep constant SlideTransition -> GrassBagMaterializeTransition tree depth when
          // `byDrag` flips on swipe-dismiss so `_IntrinsicLiquidGlassSheetState` NEVER unmounts
          // or resets `_dragSpring` back to y=0!
          return SlideTransition(
            position: byDrag ? const AlwaysStoppedAnimation<Offset>(Offset.zero) : _sheetSlide,
            child: GrassBagMaterializeTransition(
              animation: byDrag ? widget.animation : kAlwaysCompleteAnimation,
              tier: widget.tier,
              alignment: Alignment.bottomCenter,
              scaleFrom: 1.0,
              contentSigma: 0.0,
              child: child!,
            ),
          );
        },
      );
    } else if (widget.tier == GrassBagGlassTier.solid || kIsWeb) {
      transitionedChild = FadeTransition(
        opacity: _curve,
        child: ScaleTransition(
          scale: _dialogScale,
          alignment: widget.alignment,
          child: widget.child,
        ),
      );
    } else {
      transitionedChild = SlideTransition(
        position: _dialogSlide,
        child: GrassBagMaterializeTransition(
          animation: widget.animation,
          tier: widget.tier,
          alignment: widget.alignment,
          scaleFrom: 0.95,
          contentSigma: 0.0,
          child: widget.child,
        ),
      );
    }

    return Stack(
      fit: StackFit.expand,
      children: [
        // Gesture-coupled barrier scrim owned by this route transition state so its lifetime
        // matches the exact exit transition (never disposed prematurely on Navigator.pop!).
        IgnorePointer(
          child: AnimatedBuilder(
            animation: Listenable.merge([widget.animation, _dragDismissProgress]),
            builder: (_, __) {
              final routeOpacity = Curves.easeOut.transform(widget.animation.value).clamp(0.0, 1.0);
              final dragFade = (1.0 - _dragDismissProgress.value).clamp(0.0, 1.0);
              final alpha = widget.scrimColor.a * routeOpacity * dragFade;
              if (alpha <= 0.002) return const SizedBox.shrink();
              return ColoredBox(color: widget.scrimColor.withValues(alpha: alpha));
            },
          ),
        ),
        _SheetDragProgressScope(
          progressNotifier: _dragDismissProgress,
          dismissedByDragNotifier: _dismissedByDrag,
          child: transitionedChild,
        ),
      ],
    );
  }
}

/// Exposes active sheet expansion detent and available body height to expandable
/// sheet bodies (diff viewers, error detail, command output) without forcing
/// non-subscribing sheets to rebuild during IME transitions.
class GrassBagSheetMetrics extends InheritedWidget {
  const GrassBagSheetMetrics({
    super.key,
    required this.expanded,
    required this.maxBodyHeight,
    this.keyboardVisible = false,
    this.keyboardProgress = 0.0,
    required super.child,
  });

  final bool expanded;
  final double maxBodyHeight;
  final bool keyboardVisible;
  final double keyboardProgress;

  static GrassBagSheetMetrics? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<GrassBagSheetMetrics>();

  @override
  bool updateShouldNotify(GrassBagSheetMetrics oldWidget) =>
      expanded != oldWidget.expanded ||
      keyboardVisible != oldWidget.keyboardVisible ||
      (keyboardProgress - oldWidget.keyboardProgress).abs() > 0.02 ||
      (maxBodyHeight - oldWidget.maxBodyHeight).abs() > 1.0;
}

class _SheetKeyboardFrame extends StatefulWidget {
  const _SheetKeyboardFrame({
    required this.size,
    required this.viewPad,
    required this.isDesktopDialog,
    required this.child,
    this.expanded = false,
    this.wideLayout = false,
    this.preferredHeight,
    this.scrollableBody = true,
    this.compactChrome = false,
  });

  final Size size;
  final EdgeInsets viewPad;
  final bool isDesktopDialog;
  final bool expanded;
  final bool wideLayout;
  final double? preferredHeight;
  final bool scrollableBody;
  final bool compactChrome;
  final Widget child;

  @override
  State<_SheetKeyboardFrame> createState() => _SheetKeyboardFrameState();
}

class _SheetKeyboardFrameState extends State<_SheetKeyboardFrame>
    with SingleTickerProviderStateMixin {
  Timer? _settleTimer;
  double? _settledMaxH;
  bool _ensureVisibleScheduled = false;
  late final SingleSpringController _expandSpring;

  @override
  void initState() {
    super.initState();
    _expandSpring = SingleSpringController(
      vsync: this,
      spring: GrassBagMotion.sheetSpring,
      initialValue: widget.expanded ? 1.0 : 0.0,
    );
  }

  @override
  void didUpdateWidget(covariant _SheetKeyboardFrame oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.expanded != widget.expanded) {
      final target = widget.expanded ? 1.0 : 0.0;
      if (mounted && GrassBagMotion.reduceMotion(context)) {
        _expandSpring.setValue(target);
      } else {
        _expandSpring.animateTo(target);
      }
    }
  }

  void _scheduleEnsureFocusedVisible() {
    if (_ensureVisibleScheduled) return;
    _ensureVisibleScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _ensureVisibleScheduled = false;
      if (!mounted) return;
      final focusedCtx = FocusManager.instance.primaryFocus?.context;
      if (focusedCtx != null && focusedCtx.mounted) {
        Scrollable.ensureVisible(
          focusedCtx,
          duration: GrassBagMotion.duration(context, const Duration(milliseconds: 160)),
          curve: Curves.easeOutCubic,
          alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
        );
      }
    });
  }

  @override
  void dispose() {
    _settleTimer?.cancel();
    _expandSpring.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final kbInset = MediaQuery.viewInsetsOf(context).bottom;
    final baseMargin = widget.isDesktopDialog
        ? 24.0
        : (widget.viewPad.bottom > 0 ? widget.viewPad.bottom + 8.0 : 12.0);
    final targetBottom = math.max(
      baseMargin,
      kbInset + (widget.isDesktopDialog ? 16.0 : 10.0),
    );
    final liftY = (targetBottom - baseMargin).clamp(0.0, widget.size.height);
    final topMargin = widget.viewPad.top + 16.0;
    final rawAvailableH = widget.size.height > 88.0
        ? (widget.size.height - topMargin - targetBottom).clamp(88.0, widget.size.height)
        : 88.0;
    final defaultCapH = widget.compactChrome
        ? 420.0
        : (widget.isDesktopDialog ? 700.0 : 660.0);
    final hintedCapH = widget.preferredHeight != null
        ? (widget.scrollableBody
            ? math.max(defaultCapH, widget.preferredHeight!)
            : widget.preferredHeight!)
        : defaultCapH;
    final expandedCapH = math.max(hintedCapH, widget.size.height - topMargin - baseMargin);
    final kbVisible = kbInset > 40.0;
    final kbProgress = (kbInset / 160.0).clamp(0.0, 1.0);
    final capH = widget.expanded
        ? expandedCapH
        : (widget.isDesktopDialog
            ? hintedCapH
            : (hintedCapH + (expandedCapH - hintedCapH) * kbProgress));
    final unclampedMaxH = math.min(capH, rawAvailableH).clamp(88.0, capH);

    final prevSettled = _settledMaxH;
    // Track live 120Hz keyboard opening AND closing smoothly without a 90ms post-flight freeze/snap!
    _settleTimer?.cancel();
    _settledMaxH = unclampedMaxH;
    if (prevSettled != null && unclampedMaxH < prevSettled - 1.0) {
      _scheduleEnsureFocusedVisible();
    }

    final collapsedMaxH = math.min(hintedCapH, rawAvailableH).clamp(88.0, hintedCapH);
    final expandedMaxH = math.min(expandedCapH, rawAvailableH).clamp(88.0, expandedCapH);
    final isFoldableOrMediumTablet = !widget.isDesktopDialog && widget.size.width >= 600.0;
    final maxSafeDialogW = math.max(300.0, widget.size.width - 32.0);
    final baseMaxW = widget.isDesktopDialog
        ? math.min(maxSafeDialogW, widget.wideLayout ? 860.0 : 520.0)
        : (isFoldableOrMediumTablet
            ? math.min(widget.size.width - 48.0, widget.wideLayout ? 720.0 : 560.0)
            : (widget.wideLayout ? 680.0 : 448.0));
    final expandedMaxW = widget.isDesktopDialog
        ? math.min(maxSafeDialogW, widget.wideLayout ? 1080.0 : 660.0)
        : (isFoldableOrMediumTablet
            ? math.min(widget.size.width - 32.0, widget.wideLayout ? 780.0 : 640.0)
            : (widget.wideLayout ? 680.0 : 448.0));

    // CustomSingleChildLayout smoothly interpolates expand/collapse detents via spring
    // while clamping short/tall sheets cleanly above the IME!
    return MediaQuery.removeViewInsets(
      context: context,
      removeBottom: true,
      child: ListenableBuilder(
        listenable: _expandSpring,
        child: widget.child,
        builder: (_, child) {
          final e = _expandSpring.value.clamp(0.0, 1.0);
          final springMaxH = kbInset > 0.5
              ? math.min(_settledMaxH ?? unclampedMaxH, capH)
              : (collapsedMaxH + (expandedMaxH - collapsedMaxH) * e);
          final horizontalMargin = (!widget.isDesktopDialog && widget.wideLayout)
              ? (16.0 - 8.0 * e)
              : 16.0;
          final maxW = baseMaxW + (expandedMaxW - baseMaxW) * e;
          return GrassBagSheetMetrics(
            expanded: widget.expanded,
            maxBodyHeight: math.max(180.0, springMaxH - (120.0 - 48.0 * kbProgress)),
            keyboardVisible: kbVisible,
            keyboardProgress: kbProgress,
            child: CustomSingleChildLayout(
              delegate: _SafeSheetKeyboardLayoutDelegate(
                isDesktopDialog: widget.isDesktopDialog,
                topMargin: topMargin,
                baseMargin: baseMargin,
                horizontalMargin: horizontalMargin,
                targetBottom: targetBottom,
                liftY: liftY,
                maxWidth: maxW,
                maxHeight: springMaxH,
              ),
              child: child!,
            ),
          );
        },
      ),
    );
  }
}

class _SafeSheetKeyboardLayoutDelegate extends SingleChildLayoutDelegate {
  const _SafeSheetKeyboardLayoutDelegate({
    required this.isDesktopDialog,
    required this.topMargin,
    required this.baseMargin,
    required this.horizontalMargin,
    required this.targetBottom,
    required this.liftY,
    required this.maxWidth,
    required this.maxHeight,
  });

  final bool isDesktopDialog;
  final double topMargin;
  final double baseMargin;
  final double horizontalMargin;
  final double targetBottom;
  final double liftY;
  final double maxWidth;
  final double maxHeight;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    final availW = math.max(0.0, constraints.maxWidth - horizontalMargin * 2.0);
    final availH = math.max(88.0, constraints.maxHeight - topMargin - baseMargin);
    return BoxConstraints(
      maxWidth: math.min(availW, maxWidth),
      maxHeight: math.min(availH, maxHeight),
    );
  }

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final dx = ((size.width - childSize.width) / 2.0)
        .clamp(horizontalMargin, math.max(horizontalMargin, size.width - horizontalMargin))
        .toDouble();
    final double dy;
    if (isDesktopDialog) {
      final centered = (size.height - childSize.height) / 2.0 - liftY * 0.5;
      final maxTop = math.max(topMargin, size.height - baseMargin - childSize.height);
      dy = centered.clamp(topMargin, maxTop).toDouble();
    } else {
      final desired = size.height - targetBottom - childSize.height;
      dy = math.max(topMargin, desired);
    }
    return Offset(dx, dy);
  }

  @override
  bool shouldRelayout(_SafeSheetKeyboardLayoutDelegate old) =>
      isDesktopDialog != old.isDesktopDialog ||
      topMargin != old.topMargin ||
      baseMargin != old.baseMargin ||
      horizontalMargin != old.horizontalMargin ||
      targetBottom != old.targetBottom ||
      liftY != old.liftY ||
      maxWidth != old.maxWidth ||
      maxHeight != old.maxHeight;
}

/// Concentric `16pt` carved crystal glass well nested inside a floating sheet/dialog (`32pt` - `16px`).
class _SheetSectionCard extends StatelessWidget {
  const _SheetSectionCard({required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return GrassBagSheetSection(
      padding: const EdgeInsets.symmetric(vertical: 3),
      showDividers: true,
      dividerIndent: 62,
      children: children,
    );
  }
}

void showWorkspaceSheet(
  BuildContext context,
  WidgetRef ref, {
  GlassMorphAnchor? morphFrom,
  bool forSidebarFilter = false,
}) {
  if (!forSidebarFilter && ref.read(appProvider).isTemporaryChat) {
    ref
        .read(appProvider.notifier)
        .showToast('临时聊天不能切换工作区', tone: ToastTone.info);
    return;
  }
  showGrassBagSheet(
    context,
    title: forSidebarFilter ? '按工作区筛选' : '选择工作区',
    icon: CupertinoIcons.folder_fill,
    preferredHeight: 480,
    morphFrom: morphFrom,
    bodyBuilder: (ctx) => _WorkspacePickerSheetBody(
      hostContext: context,
      forSidebarFilter: forSidebarFilter,
    ),
  );
}

class _WorkspacePickerSheetBody extends ConsumerStatefulWidget {
  const _WorkspacePickerSheetBody({
    required this.hostContext,
    required this.forSidebarFilter,
  });

  final BuildContext hostContext;
  final bool forSidebarFilter;

  @override
  ConsumerState<_WorkspacePickerSheetBody> createState() => _WorkspacePickerSheetBodyState();
}

class _WorkspacePickerSheetBodyState extends ConsumerState<_WorkspacePickerSheetBody> {
  static final RegExp _homePrefixRe = RegExp(r'^/(?:Users|home)/[^/]+/');
  final TextEditingController _searchCtrl = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(
      appProvider.select(
        (s) => (
          workspaces: s.workspaces,
          sessions: s.sessions,
          sidebarWorkspaceFilter: s.sidebarWorkspaceFilter,
          activeWorkspace: s.activeWorkspace,
          isTemporaryChat: s.isTemporaryChat,
          connectionPhase: s.connectionPhase,
          activeHost: s.activeHost,
          activeHostNeedsAuth: s.activeHost.needsAuth,
          glassTier: s.glassTier,
        ),
      ),
    );
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final wsList = state.workspaces;
    final q = _query.trim().toLowerCase();
    final filteredWs = q.isEmpty
        ? wsList
        : wsList
            .where((w) =>
                w.name.toLowerCase().contains(q) ||
                w.path.toLowerCase().contains(q))
            .toList(growable: false);

    String normPath(String p) {
      var s = p.trim();
      while (s.length > 1 && (s.endsWith('/') || s.endsWith('\\'))) {
        s = s.substring(0, s.length - 1);
      }
      return s;
    }

    // Single O(S) pass for workspace session counts & ungrouped cwd count (replaces O(W × S)!)
    final wsByPath = {
      for (final w in wsList)
        if (w.explicit && w.path.isNotEmpty) normPath(w.path): w,
    };
    final countByWsId = <String, int>{};
    final countByWsName = <String, int>{};
    final countByCwd = <String, int>{};
    var ungroupedWithCwd = 0;
    var totalActiveSessions = 0;
    for (final s in state.sessions) {
      if (s.archived) continue;
      totalActiveSessions++;
      final wsId = s.workspaceId;
      final wsName = s.workspaceName;
      final cwd = s.cwd;
      final normCwd = (cwd != null && cwd.trim().isNotEmpty) ? normPath(cwd) : '';
      if (wsId != null && wsId.isNotEmpty) {
        countByWsId[wsId] = (countByWsId[wsId] ?? 0) + 1;
      } else if (normCwd.isNotEmpty && !wsByPath.containsKey(normCwd)) {
        ungroupedWithCwd++;
      }
      if (wsName != null && wsName.isNotEmpty) {
        countByWsName[wsName] = (countByWsName[wsName] ?? 0) + 1;
      }
      if (normCwd.isNotEmpty) {
        countByCwd[normCwd] = (countByCwd[normCwd] ?? 0) + 1;
      }
    }
    final activeKey = widget.forSidebarFilter
        ? (state.sidebarWorkspaceFilter ?? '')
        : state.activeWorkspace;
    final normActiveKey = activeKey.isNotEmpty ? normPath(activeKey) : '';
    final hasExactIdOrPathMatch = activeKey.isNotEmpty &&
        wsList.any((w) =>
            (w.id.isNotEmpty && w.id == activeKey) ||
            (w.path.isNotEmpty && normPath(w.path) == normActiveKey));

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (wsList.length > 5) ...[
          GrassBagGlassSearchBar(
            controller: _searchCtrl,
            placeholder: '搜索 ${wsList.length} 个工作区名称或路径…',
            tier: state.glassTier,
            insideGlass: true,
            onChanged: (v) => setState(() => _query = v),
            onSubmitted: (_) {
              if (q.isEmpty || filteredWs.isEmpty) return;
              final w = filteredWs.first;
              final uniqueKey =
                  w.id.isNotEmpty ? w.id : (w.path.isNotEmpty ? w.path : w.name);
              if (widget.forSidebarFilter) {
                ctrl.setSidebarWorkspaceFilter(uniqueKey);
              } else {
                ctrl.setWorkspace(uniqueKey);
              }
              Navigator.of(context).pop();
            },
          ),
          const SizedBox(height: 10),
        ],
        if (widget.forSidebarFilter && q.isEmpty) ...[
          _SheetSectionCard(
            children: [
              _SheetOptionRow(
                icon: CupertinoIcons.square_stack_3d_down_right_fill,
                iconColor: t.primary,
                title: '全部工作区',
                badge: '$totalActiveSessions 条对话',
                selected: state.sidebarWorkspaceFilter == null,
                onTap: () {
                  ctrl.setSidebarWorkspaceFilter(null);
                  Navigator.of(context).pop();
                },
              ),
            ],
          ),
          const SizedBox(height: 10),
        ],
        ConstrainedBox(
          constraints: BoxConstraints(minHeight: wsList.length > 5 ? 200 : 0),
          child: wsList.isEmpty
              ? _SheetSectionCard(
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 18, 16, 16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 40,
                            height: 40,
                            alignment: Alignment.center,
                            decoration: ShapeDecoration(
                              color: (state.activeHostNeedsAuth ? t.warn : t.primary)
                                  .withValues(alpha: t.isDark ? 0.18 : 0.10),
                              shape: RoundedSuperellipseBorder(
                                borderRadius: BorderRadius.circular(12),
                              ),
                            ),
                            child: Icon(
                              state.activeHostNeedsAuth
                                  ? CupertinoIcons.lock_shield_fill
                                  : (state.connectionPhase != ConnectionPhase.connected
                                      ? CupertinoIcons.wifi_slash
                                      : CupertinoIcons.folder),
                              size: 19,
                              color: state.activeHostNeedsAuth ? t.warn : t.primary,
                            ),
                          ),
                          const SizedBox(height: 10),
                          Text(
                            state.activeHostNeedsAuth
                                ? '需先完成主机「${state.activeHost.name}」授权才能浏览目录'
                                : (state.connectionPhase != ConnectionPhase.connected
                                    ? '未连接主机，连接后可同步工作区'
                                    : '暂无工作区，可在下方挂载项目目录'),
                            textAlign: TextAlign.center,
                            style: TextStyle(fontSize: 13, height: 1.42, color: t.text2),
                          ),
                          if (state.activeHostNeedsAuth) ...[
                            const SizedBox(height: 12),
                            GrassBagPrimaryGlassButton(
                              label: '立即授权',
                              icon: CupertinoIcons.lock_shield_fill,
                              height: 36,
                              tier: state.glassTier,
                              insideGlass: true,
                              onTap: () {
                                final hostCtx = widget.hostContext;
                                final host = state.activeHost;
                                Navigator.of(context).pop();
                                Future<void>.delayed(const Duration(milliseconds: 180), () {
                                  if (hostCtx.mounted) showRemoteHostAuthSheet(hostCtx, ref, host);
                                });
                              },
                            ),
                          ] else if (state.connectionPhase != ConnectionPhase.connected) ...[
                            const SizedBox(height: 12),
                            GrassBagSecondaryGlassButton(
                              label: '重试连接',
                              icon: CupertinoIcons.refresh,
                              height: 34,
                              padding: const EdgeInsets.symmetric(horizontal: 18),
                              tier: state.glassTier,
                              insideGlass: true,
                              accentForeground: false,
                              onTap: () => ctrl.probeAndRefreshHost(state.activeHost.id),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                )
              : filteredWs.isEmpty
                  ? _SheetSectionCard(
                      children: [
                        Padding(
                          padding: const EdgeInsets.all(16),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                '未找到匹配「$_query」的工作区',
                                style: TextStyle(fontSize: 13, color: t.text3),
                              ),
                              const SizedBox(height: 10),
                              GrassBagSecondaryGlassButton(
                                label: '清除搜索',
                                icon: CupertinoIcons.clear_circled,
                                height: 34,
                                padding: const EdgeInsets.symmetric(horizontal: 14),
                                tier: state.glassTier,
                                insideGlass: true,
                                accentForeground: true,
                                onTap: () {
                                  _searchCtrl.clear();
                                  setState(() => _query = '');
                                },
                              ),
                            ],
                          ),
                        ),
                      ],
                    )
                  : _SheetSectionCard(
                      children: [
                        for (int i = 0; i < filteredWs.length; i++) ...[
                          () {
                            final w = filteredWs[i];
                            final normWPath = w.path.isNotEmpty ? normPath(w.path) : '';
                            final count = countByWsId[w.id] ??
                                (normWPath.isNotEmpty ? countByCwd[normWPath] : null) ??
                                countByWsName[w.name] ??
                                0;
                            final selected = activeKey.isNotEmpty &&
                                ((w.id.isNotEmpty && activeKey == w.id) ||
                                    (normWPath.isNotEmpty && normActiveKey == normWPath) ||
                                    (!hasExactIdOrPathMatch && activeKey == w.name));
                            final shortPath = w.path.replaceFirst(_homePrefixRe, '~/');
                            return _SheetOptionRow(
                              icon: w.isPhoneStorage
                                  ? CupertinoIcons.device_phone_portrait
                                  : (w.explicit ? CupertinoIcons.folder_fill : CupertinoIcons.folder),
                              iconColor: w.isPhoneStorage
                                  ? t.dusk
                                  : (w.explicit ? t.primary : t.text2),
                              title: w.name,
                              badge: count > 0
                                  ? '$count 条'
                                  : (w.explicit ? '已归组' : '目录'),
                              subtitle: shortPath,
                              monoSubtitle: true,
                              selected: selected,
                              trailingExtra: w.explicit
                                  ? Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Tooltip(
                                          message: '重命名工作区',
                                          child: Semantics(
                                            button: true,
                                            label: '重命名工作区 ${w.name}',
                                            child: GrassBagSpringTap(
                                              pressedScale: 0.88,
                                              enablePointerGlow: false,
                                              haptic: true,
                                              onTap: () => _openRenameWorkspaceSheet(context, w),
                                              child: SizedBox(
                                                width: 40,
                                                height: 40,
                                                child: Center(
                                                  child: Icon(CupertinoIcons.pencil, size: 15.5, color: t.text3),
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 6),
                                        Tooltip(
                                          message: '移除工作区',
                                          child: Semantics(
                                            button: true,
                                            label: '移除工作区 ${w.name}',
                                            child: GrassBagSpringTap(
                                              pressedScale: 0.88,
                                              enablePointerGlow: false,
                                              haptic: true,
                                              onTap: () async {
                                                final ok = await showGrassBagConfirmDialog(
                                                  context,
                                                  title: '移除工作区「${w.name}」？',
                                                  message: '仅从工作区列表中移除映射，不会删除磁盘目录或任何代码文件。',
                                                  confirmLabel: '移除',
                                                  isDestructive: true,
                                                );
                                                if (ok) await ctrl.deleteWorkspaceItem(w);
                                              },
                                              child: SizedBox(
                                                width: 40,
                                                height: 40,
                                                child: Center(
                                                  child: Icon(CupertinoIcons.trash, size: 15.5, color: t.err),
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                      ],
                                    )
                                  : null,
                              onTap: () {
                                final uniqueKey = w.id.isNotEmpty
                                    ? w.id
                                    : (w.path.isNotEmpty ? w.path : w.name);
                                if (widget.forSidebarFilter) {
                                  ctrl.setSidebarWorkspaceFilter(uniqueKey);
                                } else {
                                  ctrl.setWorkspace(uniqueKey);
                                }
                                Navigator.of(context).pop();
                              },
                            );
                          }(),
                          if (i < filteredWs.length - 1)
                            Divider(height: 0.5, indent: 62, endIndent: 14, color: t.sep),
                        ],
                      ],
                    ),
        ),
        if (!state.isTemporaryChat &&
            ungroupedWithCwd > 0 &&
            state.connectionPhase == ConnectionPhase.connected) ...[
          const SizedBox(height: 10),
          GrassBagSecondaryGlassButton(
            label: '将 $ungroupedWithCwd 条对话按文件夹归组为工作区',
            icon: CupertinoIcons.folder_badge_plus,
            tier: state.glassTier,
            insideGlass: true,
            onTap: () {
              Navigator.of(context).pop();
              ctrl.organizeWorkspacesByCwd();
            },
          ),
        ],
        if (!state.isTemporaryChat) ...[
          const SizedBox(height: 10),
          Builder(
            builder: (_) {
              final blockedByAuth = state.activeHostNeedsAuth;
              return GrassBagSecondaryGlassButton(
                label: blockedByAuth ? '请先完成主机授权后再浏览目录' : '浏览与挂载新工作区目录',
                icon: CupertinoIcons.plus_circle,
                height: 40,
                tier: state.glassTier,
                insideGlass: true,
                accentForeground: !blockedByAuth,
                enabled: !blockedByAuth,
                onTap: blockedByAuth
                    ? null
                    : () {
                        final hostCtx = widget.hostContext;
                        Navigator.of(context).pop();
                        // Defer chained sheet opening until the outgoing barrier fades cleanly.
                        Future<void>.delayed(const Duration(milliseconds: 180), () {
                          if (hostCtx.mounted) showWorkspaceDirectoryBrowserSheet(hostCtx);
                        });
                      },
              );
            },
          ),
        ],
      ],
    );
  }
}

void _openRenameWorkspaceSheet(BuildContext context, WorkspaceItem ws) {
  showGrassBagSheet<void>(
    context,
    title: '重命名工作区',
    subtitle: ws.path,
    bodyBuilder: (_) => _RenameWorkspaceSheetBody(ws: ws),
  );
}

class _RenameWorkspaceSheetBody extends ConsumerStatefulWidget {
  const _RenameWorkspaceSheetBody({required this.ws});
  final WorkspaceItem ws;

  @override
  ConsumerState<_RenameWorkspaceSheetBody> createState() => _RenameWorkspaceSheetBodyState();
}

class _RenameWorkspaceSheetBodyState extends ConsumerState<_RenameWorkspaceSheetBody> {
  late final TextEditingController _ctrl;
  String? _err;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: widget.ws.name);
    if (_ctrl.text.isNotEmpty) {
      _ctrl.selection = TextSelection(baseOffset: 0, extentOffset: _ctrl.text.length);
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving) return;
    final clean = _ctrl.text.trim();
    if (clean.isEmpty) {
      setState(() => _err = '工作区名称不能为空');
      return;
    }
    setState(() => _saving = true);
    try {
      final ok = await ref.read(appProvider.notifier).renameWorkspaceItem(widget.ws, clean);
      if (ok && mounted) Navigator.of(context).pop();
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final tier = ref.watch(appProvider.select((s) => s.glassTier));
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GrassBagTextField(
          controller: _ctrl,
          autofocus: true,
          placeholder: '输入新的工作区名称…',
          insideGlass: true,
          hasError: _err != null,
          suffix: ValueListenableBuilder<TextEditingValue>(
            valueListenable: _ctrl,
            builder: (_, val, __) => val.text.isEmpty
                ? const SizedBox.shrink()
                : Semantics(
                    button: true,
                    label: '清空名称',
                    child: GrassBagSpringTap(
                      haptic: true,
                      pressedScale: 0.88,
                      enablePointerGlow: false,
                      onTap: () {
                        _ctrl.clear();
                        if (_err != null) setState(() => _err = null);
                      },
                      child: SizedBox(
                        width: 34,
                        height: 34,
                        child: Center(
                          child: Icon(CupertinoIcons.xmark_circle_fill, size: 16, color: t.text3),
                        ),
                      ),
                    ),
                  ),
          ),
          onChanged: (_) {
            if (_err != null) setState(() => _err = null);
          },
          onSubmitted: (_) => _save(),
        ),
        if (_err != null) ...[
          const SizedBox(height: 6),
          Text(_err!, style: TextStyle(fontSize: 12, color: t.err)),
        ],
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
                label: _saving ? '保存中…' : '保存',
                tier: tier,
                insideGlass: true,
                enabled: !_saving,
                onTap: _saving ? null : _save,
              ),
            ),
          ],
        ),
      ],
    );
  }
}

/// Interactive native directory browser backed by `/gbridge/v1/fs/browse` (`ctrl.browseRemoteFs`)
/// with clickable path breadcrumbs, home/quick jumps, inline `mkdir`, and safe error display.
/// Owns its own [ConsumerState] `ref` & text controllers so popping an upstream sheet never
/// causes a disposed-ref crash.
void showWorkspaceDirectoryBrowserSheet(BuildContext context, [WidgetRef? unusedRef]) {
  showGrassBagSheet<void>(
    context,
    title: '挂载工作区',
    preferredHeight: 560,
    expandable: true,
    scrollableBody: false,
    bodyBuilder: (_) => const _WorkspaceDirectoryBrowserBody(),
  );
}

class _WorkspaceDirectoryBrowserBody extends ConsumerStatefulWidget {
  const _WorkspaceDirectoryBrowserBody();

  @override
  ConsumerState<_WorkspaceDirectoryBrowserBody> createState() =>
      _WorkspaceDirectoryBrowserBodyState();
}

class _WorkspaceDirectoryBrowserBodyState extends ConsumerState<_WorkspaceDirectoryBrowserBody> {
  late final TextEditingController _pathCtrl;
  final TextEditingController _nameCtrl = TextEditingController();
  final TextEditingController _newFolderCtrl = TextEditingController();

  String _currentPath = '';
  String? _parentPath;
  String? _homePath;
  String? _browseError;
  bool _showNewFolderInput = false;
  bool _creatingFolder = false;
  String? _newFolderErr;
  List<Map<String, dynamic>> _entries = const [];
  bool _loading = true;
  bool _mounting = false;
  int _loadSeq = 0;

  @override
  void initState() {
    super.initState();
    final app = ref.read(appProvider);
    final rawInitial = app.activeWorkspaceItem?.path ?? '';
    final initialPath =
        (!app.activeHost.isLocal && GrassBagController.isAndroidContainerOnlyPath(rawInitial))
            ? ''
            : rawInitial;
    _currentPath = initialPath;
    _pathCtrl = TextEditingController(text: initialPath);
    unawaited(_loadDir(_currentPath.isEmpty ? null : _currentPath));
  }

  @override
  void dispose() {
    _pathCtrl.dispose();
    _nameCtrl.dispose();
    _newFolderCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadDir(String? dir) async {
    final seq = ++_loadSeq;
    if (mounted) {
      setState(() {
        _loading = true;
        _browseError = null;
      });
    }
    try {
      final res = await ref.read(appProvider.notifier).browseRemoteFs(path: dir);
      if (!mounted || seq != _loadSeq) return;
      final errStr = res['error']?.toString();
      final rawEnt = res['entries'];
      List<dynamic> rawList = const [];
      String? nestedPath;
      String? nestedParent;
      if (rawEnt is List) {
        rawList = rawEnt;
      } else if (rawEnt is Map) {
        nestedPath = rawEnt['path']?.toString();
        nestedParent = rawEnt['parent']?.toString();
        if (rawEnt['entries'] is List) rawList = rawEnt['entries'] as List<dynamic>;
      }
      final nextPath = res['path']?.toString().isNotEmpty == true
          ? res['path'].toString()
          : (nestedPath ?? dir ?? '~');
      final nextParent = res['parent']?.toString() ?? nestedParent;
      final nextHome = res['home']?.toString() ?? _homePath;
      final parsedEntries = rawList
          .whereType<Map<Object?, Object?>>()
          .map((m) => m.map((k, v) => MapEntry(k.toString(), v)))
          .where((m) => m['kind'] == 'directory' || m['isDir'] == true || m['type'] == 'directory')
          .toList(growable: false);
      setState(() {
        _currentPath = nextPath;
        if (nextParent != null || errStr == null || errStr.isEmpty) {
          _parentPath = nextParent;
        }
        _homePath = nextHome;
        _browseError = (errStr != null && errStr.isNotEmpty) ? errStr : null;
        _entries = parsedEntries;
        _pathCtrl.text = nextPath;
        _loading = false;
      });
    } catch (e) {
      if (!mounted || seq != _loadSeq) return;
      setState(() {
        _browseError = GrassBagController.formatReadableError(e);
        _loading = false;
      });
    }
  }

  Future<void> _createSubfolder() async {
    if (_creatingFolder) return;
    final folderName = _newFolderCtrl.text.trim();
    if (folderName.isEmpty) {
      setState(() => _newFolderErr = '请输入文件夹名称');
      return;
    }
    if (folderName == '.' ||
        folderName == '..' ||
        folderName.contains('/') ||
        folderName.contains('\\')) {
      setState(() => _newFolderErr = '文件夹名称不能包含路径分隔符或 ..');
      return;
    }
    setState(() {
      _creatingFolder = true;
      _newFolderErr = null;
    });
    try {
      final createdPath = await ref
          .read(appProvider.notifier)
          .createRemoteDirectory(_currentPath, folderName);
      if (!mounted) return;
      if (createdPath != null) {
        _newFolderCtrl.clear();
        setState(() => _showNewFolderInput = false);
        await _loadDir(createdPath);
      } else {
        setState(() => _newFolderErr = '创建目录失败，请检查目录权限或名称是否已存在');
      }
    } finally {
      if (mounted) setState(() => _creatingFolder = false);
    }
  }

  Future<void> _mountCurrentDir() async {
    if (_loading || _mounting || _browseError != null) return;
    final rawPath = _pathCtrl.text.trim().isEmpty ? _currentPath : _pathCtrl.text.trim();
    final resolved =
        (rawPath == '~' && _homePath != null && _homePath!.isNotEmpty) ? _homePath! : rawPath;
    setState(() => _mounting = true);
    try {
      final ok = await ref.read(appProvider.notifier).addWorkspace(_nameCtrl.text, resolved);
      if (ok && mounted) Navigator.of(context).pop();
    } finally {
      if (mounted) setState(() => _mounting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final tier = ref.watch(appProvider.select((s) => s.glassTier));
    final isWinPath = RegExp(r'^[A-Za-z]:[\\/]').hasMatch(_currentPath) ||
        RegExp(r'^[A-Za-z]:$').hasMatch(_currentPath);
    final winSep = _currentPath.contains('\\') ? '\\' : '/';
    final segments = _currentPath
        .split(RegExp(r'[/\\]'))
        .where((s) => s.isNotEmpty)
        .toList();
    final canStepBack = _showNewFolderInput || (_parentPath != null && _parentPath!.isNotEmpty);
    final kbVisible = GrassBagSheetMetrics.maybeOf(context)?.keyboardVisible ?? false;

    return PopScope(
      canPop: !canStepBack,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_showNewFolderInput) {
          setState(() {
            _showNewFolderInput = false;
            _newFolderErr = null;
          });
        } else if (_parentPath != null && _parentPath!.isNotEmpty) {
          unawaited(_loadDir(_parentPath));
        }
      },
      child: Column(
      mainAxisSize: MainAxisSize.max,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GrassBagTextField(
          controller: _pathCtrl,
          placeholder: '输入目录路径（支持 ~/projects）并按回车跳转',
          monospace: true,
          fontSize: 12.5,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9.5),
          insideGlass: true,
          textInputAction: TextInputAction.go,
          suffix: Padding(
            padding: const EdgeInsets.only(right: 6),
            child: GrassBagSpringTap(
              pressedScale: 0.92,
              enablePointerGlow: false,
              haptic: true,
              onTap: () {
                if (!_loading) _loadDir(_pathCtrl.text.trim());
              },
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4.5),
                decoration: BoxDecoration(
                  color: t.primarySoft,
                  borderRadius: BorderRadius.circular(99),
                ),
                child: Text(
                  '前往',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: t.primary,
                  ),
                ),
              ),
            ),
          ),
          onSubmitted: (v) => _loadDir(v.trim()),
        ),
        if (!kbVisible || !_showNewFolderInput) ...[
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: GrassBagSecondaryGlassButton(
                  label: '主目录 ~',
                  height: 36,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  tier: tier,
                  insideGlass: true,
                  accentForeground: true,
                  onTap: () => _loadDir('~'),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: GrassBagSecondaryGlassButton(
                  label: '新建',
                  icon: CupertinoIcons.folder_badge_plus,
                  height: 36,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  tier: tier,
                  insideGlass: true,
                  accentForeground: true,
                  enabled: !_loading && _browseError == null,
                  onTap: (_loading || _browseError != null)
                      ? null
                      : () => setState(() {
                            _showNewFolderInput = !_showNewFolderInput;
                            _newFolderErr = null;
                          }),
                ),
              ),
            ],
          ),
        ],
        if (segments.isNotEmpty) ...[
          const SizedBox(height: 6),
          GrassBagFresnelGlassSurface(
            borderRadius: 11,
            innerWell: true,
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  if (!isWinPath && _currentPath.startsWith('/'))
                    GestureDetector(
                      onTap: () => _loadDir(_homePath != null && _homePath!.isNotEmpty ? _homePath : '~'),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                        child: Text(
                          '/',
                          style: TextStyle(fontFamily: 'monospace', fontSize: 11.5, color: t.primary),
                        ),
                      ),
                    ),
                  for (var i = 0; i < segments.length; i++) ...[
                    if (i > 0)
                      Text(isWinPath ? ' \\ ' : ' / ', style: TextStyle(fontSize: 11, color: t.text3)),
                    Builder(
                      builder: (_) {
                        final String sub;
                        if (isWinPath) {
                          final joined = segments.take(i + 1).join(winSep);
                          sub = i == 0 ? '$joined$winSep' : joined;
                        } else if (segments.first == '~') {
                          sub = segments.take(i + 1).join('/');
                        } else {
                          sub = '/${segments.take(i + 1).join('/')}';
                        }
                        final homeClean = (_homePath ?? '').replaceAll(RegExp(r'[\\/]+$'), '');
                        final isAboveHome = !isWinPath &&
                            homeClean.startsWith('/') &&
                            sub.length < homeClean.length &&
                            homeClean.startsWith('$sub/') &&
                            !sub.startsWith('/Volumes') &&
                            !sub.startsWith('/mnt') &&
                            !sub.startsWith('/media') &&
                            !sub.startsWith('/sdcard') &&
                            !sub.startsWith('/storage');
                        return GestureDetector(
                          onTap: isAboveHome ? null : () => _loadDir(sub),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 2),
                            child: Text(
                              segments[i],
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 11.5,
                                fontWeight: i == segments.length - 1 ? FontWeight.w600 : FontWeight.w400,
                                color: i == segments.length - 1
                                    ? t.text
                                    : (isAboveHome ? t.text3 : t.primary),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
        if (_showNewFolderInput) ...[
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: GrassBagTextField(
                  controller: _newFolderCtrl,
                  autofocus: true,
                  placeholder: '输入新子文件夹名称…',
                  fontSize: 12.5,
                  hasError: _newFolderErr != null,
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                  insideGlass: true,
                  textInputAction: TextInputAction.done,
                  onSubmitted: (_) => unawaited(_createSubfolder()),
                  onChanged: (_) {
                    if (_newFolderErr != null) setState(() => _newFolderErr = null);
                  },
                ),
              ),
              const SizedBox(width: 8),
              GrassBagPrimaryGlassButton(
                label: _creatingFolder ? '创建中…' : '创建并进入',
                height: 36,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                tier: tier,
                insideGlass: true,
                enabled: !_creatingFolder,
                onTap: _creatingFolder ? null : () => unawaited(_createSubfolder()),
              ),
            ],
          ),
          if (_newFolderErr != null) ...[
            const SizedBox(height: 5),
            Text(_newFolderErr!, style: TextStyle(fontSize: 11.5, color: t.err)),
          ],
        ],
        if (!kbVisible || !_showNewFolderInput) ...[
          const SizedBox(height: 8),
          GrassBagTextField(
            controller: _nameCtrl,
            placeholder: '工作区显示名称（选填，默认取末级目录名）',
            fontSize: 13,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            insideGlass: true,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => unawaited(_mountCurrentDir()),
          ),
        ],
        const SizedBox(height: 10),
        if (_browseError != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: GrassBagFresnelGlassSurface(
              borderRadius: 12,
              innerWell: true,
              tintColor: t.errSoft,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Text(_browseError!, style: TextStyle(fontSize: 12, color: t.err)),
            ),
          ),
        Expanded(
          child: GrassBagFresnelGlassSurface(
            borderRadius: 15,
            innerWell: true,
            clipBehavior: Clip.antiAlias,
            child: _loading
              ? Center(child: GrassBagActivityIndicator(color: t.primary))
              : _browseError != null
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(18),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(CupertinoIcons.exclamationmark_circle, size: 22, color: t.err),
                            const SizedBox(height: 8),
                            Text(
                              '无法读取当前目录，请检查主机连接或路径权限后重试',
                              textAlign: TextAlign.center,
                              style: TextStyle(fontSize: 12.5, color: t.text2),
                            ),
                            const SizedBox(height: 10),
                            GrassBagSecondaryGlassButton(
                              label: '重新加载',
                              icon: CupertinoIcons.refresh,
                              height: 34,
                              padding: const EdgeInsets.symmetric(horizontal: 14),
                              tier: tier,
                              insideGlass: true,
                              accentForeground: true,
                              onTap: () {
                                final retryTarget = _pathCtrl.text.trim();
                                _loadDir(retryTarget.isNotEmpty ? retryTarget : _currentPath);
                              },
                            ),
                          ],
                        ),
                      ),
                    )
                  : ListView.separated(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      itemCount: (_parentPath != null ? 1 : 0) +
                          (_entries.isEmpty ? 1 : _entries.length),
                      separatorBuilder: (_, __) => Divider(
                        height: 0.5,
                        thickness: 0.5,
                        indent: 44,
                        endIndent: 14,
                        color: t.sep,
                      ),
                      itemBuilder: (_, idx) {
                        var cursor = idx;
                        if (_parentPath != null) {
                          if (cursor == 0) {
                            return GrassBagListTile(
                              borderRadius: 10,
                              contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                              leading: Icon(CupertinoIcons.arrow_turn_up_left, size: 15, color: t.primary),
                              title: Text('.. (返回上级目录)', style: TextStyle(fontSize: 13, color: t.primary)),
                              onTap: () => _loadDir(_parentPath),
                            );
                          }
                          cursor -= 1;
                        }
                        if (_entries.isEmpty) {
                          return Padding(
                            padding: const EdgeInsets.all(18),
                            child: Center(
                              child: Text(
                                '此目录下没有子文件夹，可直接点击下方「挂载当前目录」',
                                style: TextStyle(fontSize: 12.5, color: t.text3),
                              ),
                            ),
                          );
                        }
                        final e = _entries[cursor];
                        return GrassBagListTile(
                          borderRadius: 10,
                          contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                          leading: Icon(CupertinoIcons.folder_fill, size: 16, color: t.primary),
                          title: Text(
                            e['name']?.toString() ?? '',
                            style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
                          ),
                          showChevron: true,
                          onTap: () => _loadDir(e['path']?.toString()),
                        );
                      },
                    ),
          ),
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
                label: _mounting ? '挂载中…' : '挂载当前目录',
                tier: tier,
                insideGlass: true,
                enabled: !_loading && !_mounting && _browseError == null,
                onTap: (_loading || _mounting || _browseError != null)
                    ? null
                    : () => unawaited(_mountCurrentDir()),
              ),
            ),
          ],
        ),
      ],
    ),
    );
  }
}

void showPresetSheet(BuildContext context, WidgetRef ref, {GlassMorphAnchor? morphFrom}) {
  final openingScope = ref.read(appProvider).chatScope;
  showGrassBagSheet(
    context,
    title: '角色预设',
    icon: CupertinoIcons.sparkles,
    preferredHeight: 452,
    morphFrom: morphFrom,
    bodyBuilder: (ctx) => Consumer(
      builder: (ctx, ref, _) {
        final state = ref.watch(
          appProvider.select(
            (s) => (
              presets: s.presets,
              activePresetId: s.activePresetId,
              glassTier: s.glassTier,
              hasLockedTurns: !s.isTemporaryChat &&
                  s.activeSessionId != null &&
                  !s.activeSessionId!.startsWith('pending-session-') &&
                  s.turns.isNotEmpty,
            ),
          ),
        );
        final ctrl = ref.read(appProvider.notifier);
        final t = GrassBagTokens.of(ctx);
        final iconSpecs = [
          (CupertinoIcons.compass_fill, t.isDark ? const Color(0xFF63B4E4) : const Color(0xFF236185)),
          (CupertinoIcons.chevron_left_slash_chevron_right, t.isDark ? const Color(0xFF7FA3F2) : const Color(0xFF425EA8)),
          (CupertinoIcons.bolt_fill, t.isDark ? const Color(0xFF4AC885) : const Color(0xFF1F9D63)),
          (CupertinoIcons.person_crop_circle_fill, t.isDark ? const Color(0xFFA993DE) : const Color(0xFF6B5B8E)),
        ];
        final presets = state.presets;
        final hasLockedTurns = state.hasLockedTurns;
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (hasLockedTurns) ...[
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: t.primarySoft.withValues(alpha: 0.75),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(
                  children: [
                    Icon(CupertinoIcons.info_circle_fill, size: 15, color: t.primary),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '当前会话已开始对话，点选其他预设将自动开启新对话并设为默认',
                        style: TextStyle(fontSize: 12, color: t.text2),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
            ],
            _SheetSectionCard(
              children: [
                for (int i = 0; i < presets.length; i++) ...[
                  _SheetOptionRow(
                    icon: presets[i].isBroken
                        ? CupertinoIcons.exclamationmark_triangle_fill
                        : (presets[i].isLocal ? CupertinoIcons.sparkles : iconSpecs[i % iconSpecs.length].$1),
                    iconColor: presets[i].isBroken
                        ? t.err
                        : (presets[i].isLocal ? t.primary : iconSpecs[i % iconSpecs.length].$2),
                    title: presets[i].name,
                    badge: presets[i].isBroken
                        ? '异常'
                        : (presets[i].pendingRestart
                            ? '待重启'
                            : (presets[i].isDefault
                                ? '默认'
                                : (presets[i].bundled
                                    ? '内置'
                                    : (presets[i].isLocal ? '本地' : null)))),
                    subtitle: presets[i].isBroken ? '异常：${presets[i].broken}' : presets[i].desc,
                    selected: state.activePresetId == presets[i].id,
                    tonalSelectionOnly: true,
                    trailingExtra: IconButton(
                      tooltip: '查看预设详情与系统提示词',
                      enableFeedback: false,
                      constraints: const BoxConstraints.tightFor(width: 36, height: 36),
                      padding: EdgeInsets.zero,
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(CupertinoIcons.info_circle),
                      iconSize: 16.5,
                      color: t.text3,
                      onPressed: () {
                        final targetPreset = presets[i];
                        GrassBagHaptics.selection();
                        Navigator.of(ctx).pop();
                        showPresetDetailSheet(context, ref, targetPreset);
                      },
                    ),
                    onTap: () {
                      final targetPreset = presets[i];
                      final curState = ref.read(appProvider);
                      final current = curState.chatScope;
                      Navigator.of(ctx).pop();
                      if (openingScope != current) return;
                      if (targetPreset.isBroken || targetPreset.pendingRestart) {
                        showPresetDetailSheet(context, ref, targetPreset);
                      } else {
                        final curLocked = !curState.isTemporaryChat &&
                            curState.activeSessionId != null &&
                            !curState.activeSessionId!.startsWith('pending-session-') &&
                            curState.turns.isNotEmpty;
                        if (curLocked && targetPreset.id != curState.activePresetId) {
                          ctrl.startNewChat();
                        }
                        ctrl.setPreset(targetPreset.id);
                      }
                    },
                  ),
                  if (i < presets.length - 1)
                    Divider(height: 0.5, indent: 62, endIndent: 14, color: t.sep),
                ],
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: GrassBagSecondaryGlassButton(
                    label: '导入本地预设',
                    icon: CupertinoIcons.tray_arrow_down_fill,
                    height: 40,
                    tier: state.glassTier,
                    insideGlass: true,
                    accentForeground: true,
                    onTap: () {
                      Navigator.of(ctx).pop();
                      showImportPresetSheet(context, ref);
                    },
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: GrassBagSecondaryGlassButton(
                    label: '管理全部预设',
                    icon: CupertinoIcons.slider_horizontal_3,
                    height: 40,
                    tier: state.glassTier,
                    insideGlass: true,
                    onTap: () {
                      Navigator.of(ctx).pop();
                      Navigator.of(context).push(
                        GrassBagPageRoute<void>(builder: (_) => const PresetsManagerPage()),
                      );
                    },
                  ),
                ),
              ],
            ),
          ],
        );
      },
    ),
  );
}

/// Display only: a staged choice is not authority for the current reply.
({String current, String next})? ordinaryStagedPermissionCopy(GrassBagAppState state) {
  final staged = state.nextChatControls?.permission;
  if (state.isTemporaryChat || staged == null || staged == state.activePermissionId) return null;
  final id = state.activePermissionId;
  final active = state.effectivePermissionTiers.where((tier) => tier.id == id).firstOrNull ??
      kPermissionTiers.where((tier) => tier.id == id).firstOrNull;
  final currentName = active?.name ?? (id == 'custom' ? '自定义权限' : '权限待确认');
  return (current: '当前：$currentName', next: '下一条：${state.composerPermission.name}');
}

void showPermissionSheet(BuildContext context, WidgetRef ref, {GlassMorphAnchor? morphFrom}) {
  final openingScope = ref.read(appProvider).chatScope;
  final useAndroidList = !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  showGrassBagSheet(
    context,
    title: '操作权限',
    icon: CupertinoIcons.shield_lefthalf_fill,
    preferredHeight: 392,
    androidReadableSurface: useAndroidList,
    morphFrom: morphFrom,
    bodyBuilder: (ctx) => Consumer(
      builder: (ctx, ref, _) {
        final state = ref.watch(
          appProvider.select(
            (s) => (
              permissionTiers: s.permissionTiers,
              activePermissionId: s.activePermissionId,
              request: s.pendingChatPermission,
              deferredPermission: s.nextChatControls?.permission,
              selection: s.composerPermission.id,
              stagedCopy: ordinaryStagedPermissionCopy(s),
              allowedPrefixes: s.sessionAllowedCommandPrefixes,
            ),
          ),
        );
        final ctrl = ref.read(appProvider.notifier);
        final t = GrassBagTokens.of(ctx);
        (IconData, Color) resolvePermissionVisual(PermissionTier tier) {
          final id = tier.id.toLowerCase();
          if (id.contains('read') || id == 'plan') {
            return (
              CupertinoIcons.lock_shield_fill,
              t.isDark ? const Color(0xFF7FA3F2) : const Color(0xFF425EA8),
            );
          }
          if (id.contains('danger') ||
              id.contains('bypass') ||
              id == 'full-access' ||
              id == 'unrestricted' ||
              tier.risky) {
            return (
              CupertinoIcons.exclamationmark_shield_fill,
              t.isDark ? const Color(0xFFEA8F5C) : const Color(0xFFC2571A),
            );
          }
          if (id.contains('auto') || id.contains('full')) {
            return (
              CupertinoIcons.bolt_circle_fill,
              t.isDark ? const Color(0xFFF0B24C) : const Color(0xFFB86C11),
            );
          }
          return (
            CupertinoIcons.checkmark_shield_fill,
            t.isDark ? const Color(0xFF4AC885) : const Color(0xFF1F9D63),
          );
        }

        final permTiers = state.permissionTiers.isNotEmpty
            ? state.permissionTiers
            : ref.read(appProvider).effectivePermissionTiers;
        final prefixes = state.allowedPrefixes.toList(growable: false)..sort();
        Future<void> selectTier(PermissionTier tierItem) async {
          if (state.request?.preset == tierItem.id) {
            Navigator.of(ctx).pop();
            return;
          }
          if (tierItem.risky && state.activePermissionId != tierItem.id) {
            final ok = await showGrassBagConfirmDialog(
              ctx,
              title: '开启高权限模式「${tierItem.name}」？',
              message:
                  '${tierItem.desc}\n\n此级别允许直接改文件和执行命令，请确认工作区可信。',
              confirmLabel: '确认开启',
              isDestructive: true,
            );
            if (!ok || !ctx.mounted) return;
          }
          final current = ref.read(appProvider);
          if (current.pendingChatPermission == state.request &&
              current.nextChatControls?.permission == state.deferredPermission &&
              ctrl.canApplyPermissionChoice(openingScope, state.activePermissionId, tierItem)) {
            unawaited(ctrl.setConversationPermission(tierItem.id));
          }
          if (ctx.mounted) Navigator.of(ctx).pop();
        }

        Future<void> clearPrefixes() async {
          if (prefixes.length >= 2) {
            final ok = await showGrassBagConfirmDialog(
              ctx,
              title: '撤销全部自动放行规则？',
              message: '撤销后，本会话执行上述 ${prefixes.length} 类命令时将重新询问确认。',
              confirmLabel: '全部撤销',
              isDestructive: true,
            );
            if (!ok) return;
          }
          ctrl.clearAllowedCommandPrefixesForActiveSession();
        }

        Widget tierRow(PermissionTier tier) {
          final visual = resolvePermissionVisual(tier);
          final isSelected = state.selection == tier.id;
          return useAndroidList
              ? _AndroidPermissionTierRow(
                  tier: tier,
                  icon: visual.$1,
                  iconColor: visual.$2,
                  selected: isSelected,
                  onTap: () => selectTier(tier),
                )
              : _SheetOptionRow(
                  icon: visual.$1,
                  iconColor: visual.$2,
                  title: tier.name,
                  badge: tier.isDefault ? '默认' : (tier.risky ? '高权限' : null),
                  subtitle: tier.desc,
                  selected: isSelected,
                  warnTone: tier.risky,
                  onTap: () => selectTier(tier),
                );
        }

        final tierRows = [
          for (int i = 0; i < permTiers.length; i++) ...[
            tierRow(permTiers[i]),
            if (i < permTiers.length - 1)
              Divider(
                height: 0.5,
                thickness: 0.5,
                indent: 62,
                endIndent: 14,
                color: t.sep,
              ),
          ],
        ];
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (state.stagedCopy case final copy?) ...[
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
                decoration: ShapeDecoration(
                  color: t.primarySoft.withValues(alpha: t.isDark ? 0.65 : 0.78),
                  shape: RoundedSuperellipseBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: 1.5),
                      child: Icon(
                        CupertinoIcons.info_circle_fill,
                        size: 14,
                        color: t.primary,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Semantics(
                        key: const ValueKey('ordinary-staged-permission-summary'),
                        container: true,
                        liveRegion: true,
                        child: Text(
                          '${copy.current}\n${copy.next}',
                          style: TextStyle(fontSize: 12.2, height: 1.38, color: t.text2),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
            ],
            _SheetSectionCard(children: tierRows),
            if (prefixes.isNotEmpty && useAndroidList) ...[
              const SizedBox(height: 10),
              _AndroidPermissionRules(
                prefixes: prefixes,
                clear: clearPrefixes,
                revoke: ctrl.revokeAllowedCommandPrefix,
              ),
            ],
            if (prefixes.isNotEmpty && !useAndroidList) ...[
              const SizedBox(height: 12),
              _SheetSectionCard(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            Icon(CupertinoIcons.checkmark_shield_fill, size: 14, color: t.ok),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                '本会话已自动放行 (${prefixes.length})',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                  color: t.text,
                                ),
                              ),
                            ),
                            GrassBagSpringTap(
                              pressedScale: 0.94,
                              enablePointerGlow: false,
                              haptic: true,
                              minHitHeight: 34,
                              onTap: clearPrefixes,
                              child: Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                                child: Text(
                                  '全部撤销',
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w600,
                                    color: t.err,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            for (final p in prefixes)
                              GrassBagSpringTap(
                                pressedScale: 0.94,
                                enablePointerGlow: false,
                                haptic: true,
                                minHitHeight: 34,
                                onTap: () => ctrl.revokeAllowedCommandPrefix(p),
                                child: GrassBagFresnelGlassSurface(
                                  isPill: true,
                                  innerWell: true,
                                  interactive: true,
                                  padding: const EdgeInsets.fromLTRB(10, 5.5, 7, 5.5),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        p,
                                        style: TextStyle(
                                          fontFamily: 'monospace',
                                          fontSize: 11.5,
                                          color: t.text,
                                        ),
                                      ),
                                      const SizedBox(width: 5),
                                      Icon(
                                        CupertinoIcons.xmark_circle_fill,
                                        size: 14.5,
                                        color: t.text3,
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ],
          ],
        );
      },
    ),
  );
}

/// Unified flagship sheet header with Android TalkBack semantics separation.
/// Keeps the same concentric squircle icon + circular glass close control as
/// standard sheets while preserving distinct title/close accessibility nodes.
class _AndroidReadableSheetHeader extends StatelessWidget {
  const _AndroidReadableSheetHeader({
    required this.title,
    required this.subtitle,
    this.icon,
    this.iconColor,
    required this.onClose,
  });

  final String title;
  final String? subtitle;
  final IconData? icon;
  final Color? iconColor;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final hasSubtitle = subtitle != null && subtitle!.isNotEmpty;
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(4, 0, 0, 8),
      child: Row(
        crossAxisAlignment: hasSubtitle ? CrossAxisAlignment.start : CrossAxisAlignment.center,
        children: [
          if (icon != null) ...[
            Padding(
              padding: EdgeInsets.only(top: hasSubtitle ? 6 : 0),
              child: GrassBagSquircleIcon(
                icon: icon!,
                color: iconColor ?? t.primary,
                size: 34,
                iconSize: 16.5,
              ),
            ),
            const SizedBox(width: 10),
          ],
          Expanded(
            child: Padding(
              padding: EdgeInsets.only(top: hasSubtitle ? 4 : 0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Semantics(
                    key: const ValueKey('android-readable-sheet-title'),
                    container: true,
                    header: true,
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -0.35,
                        color: t.text,
                      ),
                    ),
                  ),
                  if (hasSubtitle) ...[
                    const SizedBox(height: 2.5),
                    Text(
                      subtitle!,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12.2, height: 1.35, color: t.text3),
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(width: 4),
          Semantics(
            key: const ValueKey('android-readable-sheet-close'),
            container: true,
            excludeSemantics: true,
            button: true,
            label: '关闭',
            onTap: onClose,
            child: Tooltip(
              message: '关闭',
              excludeFromSemantics: true,
              child: GrassBagSpringTap(
                onTap: onClose,
                pressedScale: 0.88,
                isCircle: true,
                enablePointerGlow: false,
                haptic: true,
                minHitWidth: 48,
                minHitHeight: 48,
                child: SizedBox(
                  width: 48,
                  height: 48,
                  child: Center(
                    child: GrassBagFresnelGlassSurface(
                      isCircle: true,
                      innerWell: true,
                      interactive: true,
                      width: 31,
                      height: 31,
                      alignment: Alignment.center,
                      child: Icon(
                        CupertinoIcons.xmark,
                        size: 13,
                        color: t.text2,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _AndroidPermissionTierRow extends StatelessWidget {
  const _AndroidPermissionTierRow({
    required this.tier,
    required this.icon,
    required this.iconColor,
    required this.selected,
    required this.onTap,
  });

  final PermissionTier tier;
  final IconData icon;
  final Color iconColor;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final accent = tier.risky ? iconColor : t.primary;
    final meta = [if (tier.isDefault) '默认', if (tier.risky) '高权限'];
    final badgeLabel = tier.isDefault ? '默认' : (tier.risky ? '高权限' : null);
    return Semantics(
      key: ValueKey('android-permission-tier-${tier.id}'),
      container: true,
      excludeSemantics: true,
      checked: selected,
      inMutuallyExclusiveGroup: true,
      label: [tier.name, ...meta, if (tier.desc.isNotEmpty) tier.desc].join('\n'),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
        child: GrassBagSpringTap(
          onTap: onTap,
          pressedScale: 0.985,
          enablePointerGlow: false,
          haptic: true,
          borderRadius: 12,
          minHitHeight: 48,
          child: AnimatedContainer(
            duration: GrassBagMotion.duration(context, const Duration(milliseconds: 200)),
            curve: Curves.easeOutCubic,
            decoration: ShapeDecoration(
              color: selected
                  ? accent.withValues(alpha: t.isDark ? 0.15 : 0.09)
                  : accent.withValues(alpha: 0.0),
              shape: RoundedSuperellipseBorder(
                borderRadius: BorderRadius.circular(12),
              ),
            ),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10.5),
            child: Row(
              children: [
                GrassBagSquircleIcon(
                  icon: icon,
                  color: iconColor,
                  size: 36,
                  iconSize: 17,
                  filled: selected,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 7,
                        runSpacing: 3,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            tier.name,
                            style: TextStyle(
                              fontSize: 14.5,
                              fontWeight: selected ? FontWeight.w700 : FontWeight.w600,
                              letterSpacing: -0.2,
                              color: t.text,
                            ),
                          ),
                          if (badgeLabel != null)
                            GrassBagFresnelGlassSurface(
                              isPill: true,
                              innerWell: true,
                              tintColor: tier.risky
                                  ? t.warnSoft
                                  : iconColor.withValues(alpha: t.isDark ? 0.22 : 0.13),
                              padding: const EdgeInsets.symmetric(horizontal: 7.5, vertical: 2),
                              child: Text(
                                badgeLabel,
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w600,
                                  color: tier.risky ? t.warn : iconColor,
                                ),
                              ),
                            ),
                        ],
                      ),
                      if (tier.desc.isNotEmpty) ...[
                        const SizedBox(height: 2.5),
                        Text(
                          tier.desc,
                          style: TextStyle(
                            fontSize: 12.2,
                            height: 1.32,
                            color: selected ? t.text2 : t.text3,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                SizedBox(
                  width: 24,
                  height: 21,
                  child: selected
                      ? Icon(CupertinoIcons.checkmark_circle_fill, size: 20.5, color: accent)
                      : null,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _AndroidPermissionRules extends StatelessWidget {
  const _AndroidPermissionRules({required this.prefixes, required this.clear, required this.revoke});

  final List<String> prefixes;
  final VoidCallback clear;
  final ValueChanged<String> revoke;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return _SheetSectionCard(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 6, 6, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Icon(CupertinoIcons.checkmark_shield_fill, size: 15, color: t.ok),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Semantics(
                      header: true,
                      child: Text(
                        '本会话已自动放行 (${prefixes.length})',
                        style: TextStyle(
                          fontSize: 12.8,
                          color: t.text,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                  TextButton(
                    style: TextButton.styleFrom(
                      foregroundColor: t.err,
                      minimumSize: const Size(48, 40),
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      textStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                    ),
                    onPressed: clear,
                    child: const Text('全部撤销'),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 7,
                runSpacing: 7,
                children: [
                  for (final prefix in prefixes)
                    Semantics(
                      container: true,
                      excludeSemantics: true,
                      button: true,
                      label: '撤销自动放行：$prefix',
                      onTap: () => revoke(prefix),
                      child: GrassBagSpringTap(
                        onTap: () => revoke(prefix),
                        pressedScale: 0.94,
                        enablePointerGlow: false,
                        haptic: true,
                        minHitHeight: 36,
                        child: GrassBagFresnelGlassSurface(
                          isPill: true,
                          innerWell: true,
                          interactive: true,
                          padding: const EdgeInsets.fromLTRB(10, 6, 7, 6),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Flexible(
                                child: Text(
                                  prefix,
                                  style: TextStyle(
                                    fontFamily: 'monospace',
                                    fontSize: 11.5,
                                    color: t.text,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 5),
                              Icon(
                                CupertinoIcons.xmark_circle_fill,
                                size: 14.5,
                                color: t.text3,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}

void showModelSheet(
  BuildContext context,
  WidgetRef ref, {
  GlassMorphAnchor? morphFrom,
  VoidCallback? onOpenModelSettings,
  VoidCallback? onAfterModelSelected,
  String? sheetTitle,
}) {
  final openingScope = ref.read(appProvider).chatScope;
  bool Function()? openingTemporaryOwnerIsCurrent;
  if (openingScope.temporary) {
    final container = ProviderScope.containerOf(context, listen: false);
    final controller = ref.read(appProvider.notifier);
    final connection = controller.liveClient;
    final welcome = connection != null &&
            connection.stream.phase == ConnectionPhase.connected
        ? connection.stream.lastWelcome
        : null;
    openingTemporaryOwnerIsCurrent = () =>
        controller.mounted &&
        connection != null &&
        welcome != null &&
        identical(controller.liveClient, connection) &&
        connection.stream.phase == ConnectionPhase.connected &&
        identical(connection.stream.lastWelcome, welcome) &&
        container.read(appProvider).chatScope == openingScope;
  }
  const effortHints = {
    '自动': '按问题难度自动调节思考深度',
    '极速': '极简思考 · 超快首字响应',
    '关闭': '关闭长思考 · 最快直出',
    '低': '快速直出 · 低延迟',
    '中': '均衡思考 · 日常推荐',
    '高': '深度多步 · 复杂工程',
    '超高': '强推理深度 · 复杂排查',
    '极高': '最高推理预算 · 极限质量',
  };

  showGrassBagSheet(
    context,
    title: sheetTitle ?? '模型与思考深度',
    subtitle: onAfterModelSelected != null ? '选择新模型后将重新生成回复' : null,
    icon: CupertinoIcons.cube_box_fill,
    preferredHeight: 560,
    expandable: true,
    scrollableBody: false,
    morphFrom: morphFrom,
    bodyBuilder: (ctx) => _SearchableModelSheetBody(
      outerContext: context,
      effortHints: effortHints,
      openingTemporaryOwnerIsCurrent: openingTemporaryOwnerIsCurrent,
      onOpenModelSettings: onOpenModelSettings,
      onAfterModelSelected: onAfterModelSelected,
    ),
  );
}

class _SearchableModelSheetBody extends ConsumerStatefulWidget {
  const _SearchableModelSheetBody({
    required this.outerContext,
    required this.effortHints,
    this.openingTemporaryOwnerIsCurrent,
    this.onOpenModelSettings,
    this.onAfterModelSelected,
  });
  final BuildContext outerContext;
  final Map<String, String> effortHints;
  final bool Function()? openingTemporaryOwnerIsCurrent;
  final VoidCallback? onOpenModelSettings;
  final VoidCallback? onAfterModelSelected;

  @override
  ConsumerState<_SearchableModelSheetBody> createState() => _SearchableModelSheetBodyState();
}

class _SearchableModelSheetBodyState extends ConsumerState<_SearchableModelSheetBody> {
  final TextEditingController _searchCtrl = TextEditingController();
  String _query = '';
  final Set<String> _expandedGroups = <String>{};
  bool _initialized = false;
  bool _switchedReasoningInSheet = false;
  bool _didPopSheet = false;

  bool _canApplyModelChoice() {
    final ownerIsCurrent = widget.openingTemporaryOwnerIsCurrent;
    return ownerIsCurrent == null ||
        (mounted &&
            !_didPopSheet &&
            ModalRoute.of(context)?.isCurrent == true &&
            ownerIsCurrent());
  }

  void _closeSheetOnce() {
    if (_didPopSheet || !mounted) return;
    _didPopSheet = true;
    _switchedReasoningInSheet = false;
    Navigator.of(context).pop();
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(
      appProvider.select(
        (s) => (
          modelGroups: s.modelGroups,
          routableProvidersCount: s.routableProviders.length,
          activeModelProvider: s.selectedModelProvider,
          activeModelId: s.selectedModelId,
          modelName: s.selectedModelName,
          modelShort: s.selectedModelShort,
          modelEffort: s.selectedModelEffort,
          modelEffortId: s.selectedModelEffortId,
          recentModelKeys: s.recentModelKeys,
          glassTier: s.glassTier,
          connectionPhase: s.connectionPhase,
          activeHost: s.activeHost,
          activeHostNeedsAuth: s.activeHost.needsAuth,
        ),
      ),
    );
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final groups = state.modelGroups;

    if (!_initialized && groups.isNotEmpty) {
      _initialized = true;
      for (final g in groups) {
        if ((g.routable && g.models.length <= 6) ||
            g.id == state.activeModelProvider ||
            g.models.any((m) => m.id == state.activeModelId)) {
          _expandedGroups.add(g.id);
        }
      }
    }

    final totalModels = groups.fold<int>(0, (acc, g) => acc + g.models.length);
    ModelCatalogEntry? activeEntry;
    if (state.activeModelId.isNotEmpty) {
      for (final g in groups) {
        if (state.activeModelProvider.isNotEmpty && g.id != state.activeModelProvider) continue;
        for (final m in g.models) {
          if (m.id == state.activeModelId) {
            activeEntry = m;
            break;
          }
        }
        if (activeEntry != null) break;
      }
      if (activeEntry == null && state.activeModelProvider.isNotEmpty) {
        for (final g in groups) {
          for (final m in g.models) {
            if (m.id == state.activeModelId) {
              activeEntry = m;
              break;
            }
          }
          if (activeEntry != null) break;
        }
      }
    }
    // Non-empty model list must never leave selector empty; only empty model list may be empty.
    if (activeEntry == null && totalModels > 0) {
      final fallbackGroup =
          groups.where((g) => g.routable && g.models.isNotEmpty).firstOrNull ??
              groups.where((g) => g.models.isNotEmpty).firstOrNull;
      activeEntry = fallbackGroup?.models.first;
    }
    final effectiveModelId = activeEntry?.id ?? '';
    final effectiveProviderId = activeEntry?.providerId ?? '';
    final effectiveModelName = activeEntry?.name ?? state.modelName;
    final effectiveModelShort = activeEntry?.shortLabel ?? state.modelShort;
    final hasActiveModel = activeEntry != null;
    final supportsReasoning = activeEntry != null && activeEntry.efforts.isNotEmpty;
    final effortOpts = supportsReasoning ? activeEntry.efforts : const <ModelEffortOption>[];
    final curEffortIdx = effortOpts.isEmpty
        ? 0
        : effortOpts
            .indexWhere(
              (e) =>
                  e.id == state.modelEffortId ||
                  e.zhLabel == state.modelEffort ||
                  (state.modelEffortId.isEmpty && e.id == activeEntry!.defaultEffort),
            )
            .clamp(0, effortOpts.length - 1);
    final hint = effortOpts.isNotEmpty
        ? (widget.effortHints[effortOpts[curEffortIdx].zhLabel] ?? '')
        : '';

    final q = _query.trim().toLowerCase();
    final filteredGroups = <({ModelCatalogGroup group, List<ModelCatalogEntry> models})>[];
    for (final g in groups) {
      final matched = q.isEmpty
          ? g.models
          : g.models
              .where((m) =>
                  m.name.toLowerCase().contains(q) ||
                  m.id.toLowerCase().contains(q) ||
                  m.description.toLowerCase().contains(q) ||
                  g.name.toLowerCase().contains(q))
              .toList(growable: false);
      if (matched.isNotEmpty) {
        filteredGroups.add((group: g, models: matched));
      }
    }
    filteredGroups.sort((a, b) {
      if (a.group.routable != b.group.routable) {
        return a.group.routable ? -1 : 1;
      }
      return 0;
    });

    void selectModel(ModelCatalogGroup g, ModelCatalogEntry m, {bool forceClose = false}) {
      if (_didPopSheet || !_canApplyModelChoice()) return;
      if (!g.routable) {
        _closeSheetOnce();
        if (g.id == 'deepseek-account') {
          launchDeepSeekSignInFlow(widget.outerContext, ref);
        } else if (widget.onOpenModelSettings != null) {
          widget.onOpenModelSettings!();
        } else {
          ctrl.showToast('请先在「设置 → 模型与渠道」配置 ${g.name} 密钥', tone: ToastTone.warn);
        }
        return;
      }
      HapticFeedback.selectionClick();
      final afterSelected = widget.onAfterModelSelected;
      final ownerIsCurrent = widget.openingTemporaryOwnerIsCurrent;
      final alreadySelected = effectiveModelId == m.id &&
          (effectiveProviderId.isEmpty || effectiveProviderId == g.id);
      if (!_canApplyModelChoice()) return;
      final setFuture = ctrl.setModel(
        m.name,
        m.shortLabel,
        provider: g.id,
        modelId: m.id,
        effortId: m.efforts.any((e) => e.id == state.modelEffortId)
            ? state.modelEffortId
            : m.defaultEffort,
      );
      // One-trip Model + Effort flow:
      // When switching to a reasoning model (`m.efforts.isNotEmpty`) in the standard picker,
      // select it immediately AND keep the sheet open so the pinned Thinking Depth strip right
      // at the top updates live in front of the user! Non-reasoning models, Enter-search submit,
      // regenerate-with-model, or tapping the already-selected model a 2nd time close in 1 tap.
      final keepOpenForEffort = !forceClose &&
          afterSelected == null &&
          !alreadySelected &&
          m.efforts.length >= 2 &&
          ctrl.liveClient != null;
      if (keepOpenForEffort) {
        setState(() => _switchedReasoningInSheet = true);
        return;
      }
      _closeSheetOnce();
      if (afterSelected != null) {
        unawaited(setFuture.then((ok) {
          // This may complete after we intentionally closed the sheet.
          if (ok && (ownerIsCurrent?.call() ?? true)) afterSelected();
        }));
      }
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.max,
      children: [
        // 1. Pinned Live Search Bar at the very top so searching never scrolls off-screen!
        if (totalModels > 6) ...[
          GrassBagGlassSearchBar(
            controller: _searchCtrl,
            placeholder: '搜索 $totalModels 个可用模型或渠道…',
            tier: state.glassTier,
            insideGlass: true,
            onChanged: (v) => setState(() => _query = v),
            onSubmitted: (_) {
              if (_query.trim().isEmpty || filteredGroups.isEmpty) return;
              final firstGroup = filteredGroups.first;
              if (firstGroup.models.isEmpty) return;
              selectModel(firstGroup.group, firstGroup.models.first, forceClose: true);
            },
          ),
          const SizedBox(height: 10),
        ],

        // 2. Pinned Thinking Depth Selector — updates live when tapping any reasoning model!
        if (hasActiveModel && supportsReasoning) ...[
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Row(
              children: [
                Text(
                  '思考深度 · $effectiveModelShort',
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: t.text2),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    hint,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.end,
                    style: TextStyle(fontSize: 11.5, color: t.text3),
                  ),
                ),
                if (_switchedReasoningInSheet) ...[
                  const SizedBox(width: 8),
                  GestureDetector(
                    key: const ValueKey('model-sheet-done-btn'),
                    behavior: HitTestBehavior.opaque,
                    onTap: () {
                      GrassBagHaptics.selection();
                      _closeSheetOnce();
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3.5),
                      decoration: BoxDecoration(
                        color: t.primary,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        '完成',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: t.onPrimary,
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 6),
          GrassBagSegmentedControl(
            labels: [for (final e in effortOpts) e.zhLabel],
            selectedIndex: curEffortIdx,
            tier: state.glassTier,
            height: 38,
            onSelected: (idx) {
              if (effectiveModelId.isEmpty || !_canApplyModelChoice()) return;
              final picked = effortOpts[idx];
              ctrl.setModel(
                effectiveModelName,
                effectiveModelShort,
                provider: effectiveProviderId,
                modelId: effectiveModelId,
                effort: picked.zhLabel,
                effortId: picked.id,
                silent: true,
              );
              if (_switchedReasoningInSheet) {
                _closeSheetOnce();
              }
            },
          ),
          const SizedBox(height: 10),
        ] else if (hasActiveModel) ...[
          GrassBagFresnelGlassSurface(
            borderRadius: 13,
            innerWell: true,
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7.5),
            child: Row(
              children: [
                Icon(CupertinoIcons.info_circle, size: 13.5, color: t.text3),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '当前模型不支持调节思考深度',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11.5, color: t.text3),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
        ],

        // 3. Scrollable Model Catalog below pinned header
        Expanded(
          child: SingleChildScrollView(
            physics: const BouncingScrollPhysics(),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (groups.isNotEmpty &&
                    state.routableProvidersCount == 0 &&
                    state.connectionPhase == ConnectionPhase.connected) ...[
                  GrassBagStatusBanner(
                    tone: GrassBagBannerTone.warn,
                    icon: CupertinoIcons.sparkles,
                    title: '未配置模型密钥',
                    message: '登录 DeepSeek 或配置 API Key 后即可对话。',
                    padding: const EdgeInsets.all(11),
                    borderRadius: 14,
                    action: Row(
                      children: [
                        Expanded(
                          child: GrassBagPrimaryGlassButton(
                            label: '登录 DeepSeek',
                            icon: CupertinoIcons.person_crop_circle_badge_checkmark,
                            height: 34,
                            tier: state.glassTier,
                            insideGlass: true,
                            onTap: () {
                              final outer = widget.outerContext;
                              Navigator.of(context).pop();
                              Future<void>.delayed(const Duration(milliseconds: 160), () {
                                if (outer.mounted) launchDeepSeekSignInFlow(outer, ref);
                              });
                            },
                          ),
                        ),
                        if (widget.onOpenModelSettings != null) ...[
                          const SizedBox(width: 8),
                          Expanded(
                            child: GrassBagSecondaryGlassButton(
                              label: '配置 API Key',
                              icon: CupertinoIcons.slider_horizontal_3,
                              height: 34,
                              tier: state.glassTier,
                              insideGlass: true,
                              accentForeground: true,
                              onTap: () {
                                Navigator.of(context).pop();
                                widget.onOpenModelSettings!.call();
                              },
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                ],

                // Quick-switch strip for recently used models (disambiguated when duplicate names exist!)
                if (_query.trim().isEmpty && totalModels > 4 && state.recentModelKeys.isNotEmpty)
                  () {
                    final byKey = <String, ({ModelCatalogGroup group, ModelCatalogEntry model})>{
                      for (final g in groups)
                        for (final m in g.models) '${m.providerId}::${m.id}': (group: g, model: m),
                    };
                    final recents = <({ModelCatalogGroup group, ModelCatalogEntry model})>[
                      for (final rk in state.recentModelKeys)
                        if (byKey[rk] != null) byKey[rk]!,
                    ].take(4).toList(growable: false);
                    if (recents.isEmpty) return const SizedBox.shrink();
                    final labelCounts = <String, int>{};
                    for (final r in recents) {
                      labelCounts[r.model.shortLabel] = (labelCounts[r.model.shortLabel] ?? 0) + 1;
                    }
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Padding(
                            padding: const EdgeInsets.only(left: 4, bottom: 6),
                            child: Text(
                              '最近使用',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                                color: t.text3,
                              ),
                            ),
                          ),
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: [
                              for (final item in recents)
                                GrassBagFilterChip(
                                  label: (labelCounts[item.model.shortLabel] ?? 0) > 1
                                      ? '${item.model.shortLabel} · ${item.group.name}'
                                      : item.model.shortLabel,
                                  selected: item.model.id == state.activeModelId &&
                                      (state.activeModelProvider.isEmpty ||
                                          item.model.providerId == state.activeModelProvider),
                                  icon: item.model.supportsReasoning
                                      ? CupertinoIcons.sparkles
                                      : CupertinoIcons.cube_box,
                                  onTap: () => selectModel(item.group, item.model),
                                ),
                            ],
                          ),
                        ],
                      ),
                    );
                  }(),

                Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
        if (groups.isEmpty)
          _SheetSectionCard(
            children: [
              Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      state.activeHostNeedsAuth
                          ? '需先授权「${state.activeHost.name}」才能加载模型。'
                          : (state.connectionPhase == ConnectionPhase.connected
                              ? '请先登录 DeepSeek 或添加 API Key：'
                              : '正在加载模型目录，请确认主机已连接。'),
                      style: TextStyle(fontSize: 13, height: 1.45, color: t.text2),
                    ),
                    const SizedBox(height: 12),
                    if (state.activeHostNeedsAuth)
                      GrassBagPrimaryGlassButton(
                        label: '完成主机授权',
                        icon: CupertinoIcons.lock_shield_fill,
                        height: 38,
                        tier: state.glassTier,
                        insideGlass: true,
                        onTap: () {
                          final outer = widget.outerContext;
                          final host = state.activeHost;
                          Navigator.of(context).pop();
                          Future<void>.delayed(const Duration(milliseconds: 180), () {
                            if (outer.mounted) showRemoteHostAuthSheet(outer, ref, host);
                          });
                        },
                      )
                    else if (state.connectionPhase != ConnectionPhase.connected)
                      GrassBagSecondaryGlassButton(
                        label: '重试连接',
                        icon: CupertinoIcons.refresh,
                        height: 38,
                        tier: state.glassTier,
                        insideGlass: true,
                        accentForeground: true,
                        onTap: () => ctrl.probeAndRefreshHost(state.activeHost.id),
                      )
                    else
                      Row(
                        children: [
                          Expanded(
                            child: GrassBagPrimaryGlassButton(
                              label: '登录 DeepSeek',
                              icon: CupertinoIcons.sparkles,
                              height: 38,
                              tier: state.glassTier,
                              insideGlass: true,
                              onTap: () {
                                final outer = widget.outerContext;
                                Navigator.of(context).pop();
                                Future<void>.delayed(const Duration(milliseconds: 160), () {
                                  if (outer.mounted) launchDeepSeekSignInFlow(outer, ref);
                                });
                              },
                            ),
                          ),
                          if (widget.onOpenModelSettings != null) ...[
                            const SizedBox(width: 8),
                            Expanded(
                              child: GrassBagSecondaryGlassButton(
                                label: '管理模型渠道',
                                icon: CupertinoIcons.slider_horizontal_3,
                                height: 38,
                                tier: state.glassTier,
                                insideGlass: true,
                                accentForeground: true,
                                onTap: () {
                                  Navigator.of(context).pop();
                                  widget.onOpenModelSettings!.call();
                                },
                              ),
                            ),
                          ],
                        ],
                      ),
                  ],
                ),
              ),
            ],
          )
        else if (filteredGroups.isEmpty)
          _SheetSectionCard(
            children: [
              Padding(
                padding: const EdgeInsets.all(18),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      '未找到匹配「$_query」的模型',
                      style: TextStyle(fontSize: 13, color: t.text3),
                    ),
                    const SizedBox(height: 10),
                    GrassBagSecondaryGlassButton(
                      label: '清除搜索',
                      icon: CupertinoIcons.clear_circled,
                      height: 34,
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      tier: state.glassTier,
                      insideGlass: true,
                      accentForeground: true,
                      onTap: () {
                        _searchCtrl.clear();
                        setState(() => _query = '');
                      },
                    ),
                  ],
                ),
              ),
            ],
          )
        else
          for (int gIdx = 0; gIdx < filteredGroups.length; gIdx++) ...[
            () {
              final entry = filteredGroups[gIdx];
              final g = entry.group;
              final list = entry.models;
              final isExpanded = q.isNotEmpty || _expandedGroups.contains(g.id);
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  GrassBagSpringTap(
                    pressedScale: 0.985,
                    enablePointerGlow: false,
                    haptic: true,
                    onTap: () => setState(() {
                      if (!_expandedGroups.add(g.id)) _expandedGroups.remove(g.id);
                    }),
                    child: Padding(
                      padding: EdgeInsets.fromLTRB(4, gIdx == 0 ? 0 : 12, 4, 6),
                      child: Row(
                        children: [
                          AnimatedRotation(
                            turns: isExpanded ? 0.25 : 0.0,
                            duration: GrassBagMotion.duration(
                              context,
                              const Duration(milliseconds: 210),
                            ),
                            curve: Curves.easeOutCubic,
                            child: Icon(
                              CupertinoIcons.chevron_right,
                              size: 12,
                              color: t.text3,
                            ),
                          ),
                          const SizedBox(width: 5),
                          Expanded(
                            child: Text(
                              '${g.name} (${list.length})',
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                                color: t.text2,
                              ),
                            ),
                          ),
                          AnimatedOpacity(
                            opacity: isExpanded ? 0.0 : 1.0,
                            duration: GrassBagMotion.duration(
                              context,
                              const Duration(milliseconds: 160),
                            ),
                            child: Text(
                              '点击展开',
                              style: TextStyle(fontSize: 11, color: t.text3),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  GrassBagSmoothDisclosure(
                    expanded: isExpanded,
                    child: _SheetSectionCard(
                      children: [
                        for (int i = 0; i < list.length; i++) ...[
                          () {
                            final m = list[i];
                            final selected = effectiveModelId == m.id &&
                                (effectiveProviderId.isEmpty ||
                                    effectiveProviderId == g.id);
                            return _SheetOptionRow(
                              icon: g.id == 'deepseek-official'
                                  ? CupertinoIcons.sparkles
                                  : CupertinoIcons.cube_box_fill,
                              iconColor: g.id == 'deepseek-official'
                                  ? t.primary
                                  : (t.isDark ? const Color(0xFF7FA3F2) : const Color(0xFF425EA8)),
                              title: m.name,
                              badge: !g.routable
                                  ? '需配置密钥'
                                  : (_switchedReasoningInSheet && selected
                                      ? '已选 · 再点完成'
                                      : (m.efforts.isNotEmpty ? '可调思考' : null)),
                              subtitle: m.description.isNotEmpty ? m.description : m.id,
                              monoSubtitle: m.description.isEmpty,
                              selected: selected,
                              onTap: () => selectModel(g, m),
                            );
                          }(),
                          if (i < list.length - 1)
                            Divider(height: 0.5, indent: 62, endIndent: 14, color: t.sep),
                        ],
                      ],
                    ),
                  ),
                  ],
                );
              }(),
            ],
            ],
          ),
          if (groups.isNotEmpty && widget.onOpenModelSettings != null) ...[
            const SizedBox(height: 12),
            GrassBagSecondaryGlassButton(
              label: '管理模型渠道与 API Key',
              icon: CupertinoIcons.slider_horizontal_3,
              tier: state.glassTier,
              insideGlass: true,
              accentForeground: true,
              onTap: () {
                Navigator.of(context).pop();
                widget.onOpenModelSettings!.call();
              },
            ),
          ],
              ],
            ),
          ),
        ),
      ],
    );
  }
}

void showContextSheet(BuildContext context, WidgetRef ref, {GlassMorphAnchor? morphFrom}) {
  showGrassBagSheet(
    context,
    title: '上下文与用量',
    icon: CupertinoIcons.gauge,
    morphFrom: morphFrom,
    bodyBuilder: (ctx) => Consumer(
      builder: (ctx, ref, _) {
        final state = ref.watch(
          appProvider.select(
            (s) => (
              sessionTelemetry: s.sessionTelemetry,
              contextPct: s.contextPct,
              contextUsedK: s.contextUsedK,
              contextMaxK: s.contextMaxK,
              isCompactingContext: s.isCompactingContext,
              hasTurns: s.turns.isNotEmpty,
              isStreaming: s.isStreaming,
              glassTier: s.glassTier,
            ),
          ),
        );
        final ctrl = ref.read(appProvider.notifier);
        final t = GrassBagTokens.of(ctx);
        final tel = state.sessionTelemetry;
        final ctxColor = state.contextPct >= 85
            ? t.err
            : (state.contextPct >= 65 ? t.warn : t.ok);
        final ctxStatusLabel = state.contextPct >= 85
            ? '接近上限'
            : (state.contextPct >= 65 ? '占用偏高' : '状态充裕');
        final hitRate = tel.cacheHitRate;
        final tps = tel.effectiveTps;
        final avgTtft = tel.avgTtftMs;
        final win = tel.contextWindow;
        final hasBreakdown =
            win > 0 && (tel.systemTokens + tel.toolsTokens + tel.messageTokens) > 0;

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            _SheetSectionCard(
              children: [
                Padding(
                  padding: const EdgeInsets.all(15),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.baseline,
                        textBaseline: TextBaseline.alphabetic,
                        children: [
                          Text(
                            '${state.contextPct}%',
                            style: TextStyle(
                              fontSize: 28,
                              fontWeight: FontWeight.w700,
                              letterSpacing: -0.8,
                              fontFeatures: const [FontFeature.tabularFigures()],
                              color: state.contextPct >= 85
                                  ? t.err
                                  : state.contextPct >= 65
                                      ? t.warn
                                      : t.text,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              '已用 ${state.contextUsedK}k / ${state.contextMaxK}k',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12.5,
                                fontFeatures: const [FontFeature.tabularFigures()],
                                color: t.text3,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          GrassBagFresnelGlassSurface(
                            isPill: true,
                            innerWell: true,
                            tintColor: ctxColor.withValues(alpha: t.isDark ? 0.20 : 0.14),
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                            child: Text(
                              ctxStatusLabel,
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: ctxColor,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      // Stacked breakdown bar when DSH reports contextBreakdown, else smooth crystal bar
                      hasBreakdown
                          ? Container(
                              height: 10,
                              decoration: BoxDecoration(
                                color: t.fill2,
                                borderRadius: BorderRadius.circular(999),
                              ),
                              clipBehavior: Clip.antiAlias,
                              child: Stack(
                                fit: StackFit.expand,
                                children: [
                                  Row(
                                    children: [
                                      if (tel.systemTokens > 0)
                                        Expanded(
                                          flex: tel.systemTokens.clamp(1, win),
                                          child: Container(color: t.dusk),
                                        ),
                                      if (tel.toolsTokens > 0)
                                        Expanded(
                                          flex: tel.toolsTokens.clamp(1, win),
                                          child: Container(color: t.ok),
                                        ),
                                      if (tel.messageTokens > 0)
                                        Expanded(
                                          flex: tel.messageTokens.clamp(1, win),
                                          child: Container(color: t.primary),
                                        ),
                                      if (tel.otherContextTokens > 0)
                                        Expanded(
                                          flex: tel.otherContextTokens.clamp(1, win),
                                          child: Container(color: t.text3.withValues(alpha: 0.45)),
                                        ),
                                      if (tel.remainingContextTokens > 0)
                                        Expanded(
                                          flex: tel.remainingContextTokens,
                                          child: const SizedBox.shrink(),
                                        ),
                                    ],
                                  ),
                                  IgnorePointer(
                                    child: DecoratedBox(
                                      decoration: BoxDecoration(
                                        gradient: LinearGradient(
                                          begin: Alignment.topCenter,
                                          end: Alignment.bottomCenter,
                                          colors: [
                                            Colors.white.withValues(alpha: t.isDark ? 0.24 : 0.36),
                                            Colors.transparent,
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            )
                          : GrassBagProgressBar(
                              value: (state.contextPct / 100.0).clamp(0.02, 1.0),
                              height: 10,
                              color: state.contextPct >= 85
                                  ? t.err
                                  : (state.contextPct >= 65 ? t.warn : t.primary),
                            ),
                      const SizedBox(height: 12),
                      if (hasBreakdown) ...[
                        LayoutBuilder(
                          builder: (ctx, box) {
                            final cellW = (box.maxWidth - 10) / 2;
                            final items = [
                              _LegendDot(
                                color: t.dusk,
                                label: '系统提示',
                                value: formatCompactTokens(tel.systemTokens),
                              ),
                              _LegendDot(
                                color: t.ok,
                                label: '工具定义',
                                value: formatCompactTokens(tel.toolsTokens),
                              ),
                              _LegendDot(
                                color: t.primary,
                                label: '对话消息',
                                value: formatCompactTokens(tel.messageTokens),
                              ),
                              if (tel.remainingContextTokens > 0)
                                _LegendDot(
                                  color: t.text3.withValues(alpha: 0.45),
                                  label: '剩余可用',
                                  value: formatCompactTokens(tel.remainingContextTokens),
                                ),
                            ];
                            return Wrap(
                              spacing: 10,
                              runSpacing: 9,
                              children: [
                                for (final item in items) SizedBox(width: cellW, child: item),
                              ],
                            );
                          },
                        ),
                      ] else
                        Row(
                          children: [
                            Expanded(
                              child: _LegendDot(
                                color: t.primary,
                                label: '已用 Token',
                                value: '${state.contextUsedK}k',
                              ),
                            ),
                            Expanded(
                              child: _LegendDot(
                                color: t.ok,
                                label: '窗口上限',
                                value: '${state.contextMaxK}k',
                              ),
                            ),
                          ],
                        ),
                    ],
                  ),
                ),
              ],
            ),
            if (tel.hasAnyData) ...[
              const SizedBox(height: 10),
              _SheetSectionCard(
                children: [
                  Padding(
                    padding: const EdgeInsets.all(14),
                    child: LayoutBuilder(
                      builder: (ctx, box) {
                        final cols = box.maxWidth < 310 ? 2 : 3;
                        final cellW = (box.maxWidth - (cols - 1) * 10) / cols;
                        final metrics = [
                          _LegendDot(
                            color: t.primary,
                            label: '解码速度',
                            value: tps != null ? '${tps.toStringAsFixed(1)} t/s' : '--',
                          ),
                          _LegendDot(
                            color: t.dusk,
                            label: '平均首字',
                            value: avgTtft != null ? formatDurationMs(avgTtft) : '--',
                          ),
                          _LegendDot(
                            color: t.ok,
                            label: '缓存命中',
                            value: hitRate != null
                                ? '${(hitRate * 100).toStringAsFixed(1)}%'
                                : '--',
                          ),
                          _LegendDot(
                            color: t.ok,
                            label: '缓存读取',
                            value: formatCompactTokens(tel.cacheReadTokens),
                          ),
                          _LegendDot(
                            color: t.primary,
                            label: '新输入',
                            value: formatCompactTokens(tel.uncachedInputTokens),
                          ),
                          _LegendDot(
                            color: t.warn,
                            label: '模型输出',
                            value: formatCompactTokens(tel.outputTokens),
                          ),
                        ];
                        return Wrap(
                          spacing: 10,
                          runSpacing: 10,
                          children: [
                            for (final m in metrics) SizedBox(width: cellW, child: m),
                          ],
                        );
                      },
                    ),
                  ),
                ],
              ),
            ],
            const SizedBox(height: 12),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: Text(
                state.isStreaming
                    ? '生成结束后可精简上下文'
                    : (!state.hasTurns
                        ? '暂无历史轮次'
                        : '将早期历史压缩为摘要以释放额度'),
                style: TextStyle(fontSize: 11.5, color: t.text3),
              ),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: GrassBagPrimaryGlassButton(
                    label: state.isCompactingContext ? '正在精简上下文…' : '精简上下文',
                    icon: state.isCompactingContext ? null : CupertinoIcons.wand_stars,
                    tier: state.glassTier,
                    insideGlass: true,
                    enabled: state.hasTurns && !state.isStreaming && !state.isCompactingContext,
                    onTap: (!state.hasTurns || state.isStreaming || state.isCompactingContext)
                        ? null
                        : () => unawaited(ctrl.compactContext()),
                  ),
                ),
                const SizedBox(width: 10),
                GrassBagSecondaryGlassButton(
                  label: '新对话',
                  icon: CupertinoIcons.square_pencil,
                  tier: state.glassTier,
                  insideGlass: true,
                  onTap: () {
                    Navigator.of(ctx).pop();
                    ctrl.startNewChat();
                  },
                ),
              ],
            ),
          ],
        );
      },
    ),
  );
}

void showHostQuickSheet(
  BuildContext context,
  WidgetRef ref, {
  VoidCallback? onOpenHostSettings,
  VoidCallback? onConnected,
}) {
  final outerCtx = context;
  final current = ref.read(appProvider);
  // Single-tap direct entry into remote pairing ONLY when no local engine error needs inspection
  // (keep local host controls/logs accessible when activeHost is local!).
  if (current.hosts.length <= 1 &&
      !current.activeHost.isLocal &&
      !current.activeHost.isConnectedUsable) {
    showPairComputerSheet(
      context,
      onConnected: onConnected,
      onOpenHostSettings: onOpenHostSettings,
    );
    return;
  }
  showGrassBagSheet(
    context,
    title: '切换主机',
    icon: CupertinoIcons.desktopcomputer,
    preferredHeight: 380,
    bodyBuilder: (ctx) => Consumer(
      builder: (ctx, ref, _) {
        final state = ref.watch(
          appProvider.select(
            (s) => (
              hosts: s.hosts,
              activeHostId: s.activeHostId,
              connectionPhase: s.connectionPhase,
              glassTier: s.glassTier,
              nativeRuntimeStatus: s.nativeRuntimeStatus,
              runtimeProgressPct: s.runtimeProgressPct,
            ),
          ),
        );
        final fullState = ref.read(appProvider);
        final ctrl = ref.read(appProvider.notifier);
        final t = GrassBagTokens.of(ctx);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            _SheetSectionCard(
              children: [
                for (int i = 0; i < state.hosts.length; i++) ...[
                  Builder(
                    builder: (_) {
                      final h = state.hosts[i];
                      final healthy = fullState.hostIsHealthy(h);
                      final hasErr = fullState.hostHasError(h);
                      final needsAuth = h.needsAuth;
                      final outboxCount = fullState.outboxCountForHost(h.id);
                      final baseBadge = fullState.hostStatusBadge(h);
                      final effectiveBadge = outboxCount > 0 && h.id != state.activeHostId
                          ? (baseBadge.isEmpty
                              ? '$outboxCount 待发'
                              : '$baseBadge · $outboxCount 待发')
                          : baseBadge;
                      return _SheetOptionRow(
                        icon: h.isLocal
                            ? CupertinoIcons.device_phone_portrait
                            : (needsAuth
                                ? CupertinoIcons.lock_shield_fill
                                : CupertinoIcons.desktopcomputer),
                        iconColor: h.isLocal
                            ? (healthy ? t.ok : (hasErr ? t.err : t.primary))
                            : (healthy
                                ? t.ok
                                : (needsAuth || fullState.hostIsConnecting(h)
                                    ? t.primary
                                    : (hasErr ? t.err : t.text3))),
                        title: h.name,
                        titleBadge: (!h.isLocal && h.kernelId != kDefaultKernelId)
                            ? GrassBagKernelBadge(
                                key: ValueKey('host-switcher-kernel-badge-${h.id}'),
                                label: KernelRegistry.resolve(h.kernelId)
                                    .descriptor
                                    .effectiveShortName,
                                compact: true,
                              )
                            : null,
                        badge: effectiveBadge,
                        subtitle: h.isLocal
                            ? fullState.hostStatusLabel(h)
                            : (needsAuth
                                ? '已连通 · 点击授权'
                                : '${h.address} · ${h.latency}'),
                        monoSubtitle: !h.isLocal && !needsAuth,
                        selected: h.id == state.activeHostId,
                        warnTone: hasErr,
                        onTap: () {
                          final isSameHost = h.id == state.activeHostId;
                          if (needsAuth) {
                            if (!isSameHost) {
                              ctrl.switchHost(h.id);
                            }
                            Navigator.of(ctx).pop();
                            Future<void>.delayed(const Duration(milliseconds: 180), () {
                              if (outerCtx.mounted) {
                                showRemoteHostAuthSheet(outerCtx, ref, h);
                              }
                            });
                            return;
                          }
                          if (isSameHost && state.connectionPhase == ConnectionPhase.connected) {
                            unawaited(ctrl.refreshSessionsList(silent: true));
                          } else {
                            ctrl.switchHost(h.id);
                          }
                          Navigator.of(ctx).pop();
                        },
                      );
                    },
                  ),
                  if (i < state.hosts.length - 1)
                    Divider(height: 0.5, indent: 62, endIndent: 14, color: t.sep),
                ],
              ],
            ),
            if (state.hosts.length <= 1) ...[
              const SizedBox(height: 8),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: Text(
                  '可免插件直连局域网桌面端或主机服务',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 11.5, color: t.text3),
                ),
              ),
            ],
            const SizedBox(height: 10),
            GrassBagPrimaryGlassButton(
              key: const ValueKey('host-sheet-connect-computer-btn'),
              label: '连接电脑',
              icon: CupertinoIcons.desktopcomputer,
              height: 42,
              tier: state.glassTier,
              insideGlass: true,
              onTap: () {
                Navigator.of(ctx).pop();
                Future<void>.delayed(const Duration(milliseconds: 140), () {
                  if (outerCtx.mounted) {
                    showPairComputerSheet(
                      outerCtx,
                      onConnected: onConnected,
                      onOpenHostSettings: onOpenHostSettings,
                    );
                  }
                });
              },
            ),
            if (onOpenHostSettings != null) ...[
              const SizedBox(height: 6),
              GrassBagSpringTap(
                enablePointerGlow: false,
                haptic: true,
                onTap: () {
                  Navigator.of(ctx).pop();
                  onOpenHostSettings();
                },
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(CupertinoIcons.slider_horizontal_3, size: 13.5, color: t.primary),
                      const SizedBox(width: 5),
                      Text(
                        '管理全部主机与详情',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: t.primary,
                        ),
                      ),
                      const SizedBox(width: 2),
                      Icon(CupertinoIcons.chevron_right, size: 12, color: t.primary.withValues(alpha: 0.72)),
                    ],
                  ),
                ),
              ),
            ],
          ],
        );
      },
    ),
  );
}

/// Unified "连接电脑" pairing sheet shared by Top Bar, Onboarding, Settings, and Deep Links.
void showPairComputerSheet(
  BuildContext context, {
  String? initialInput,
  RemoteHostDiagnosis? initialDiagnosis,
  bool autoLaunchScanner = false,
  bool confirmBeforeConnect = false,
  VoidCallback? onConnected,
  VoidCallback? onOpenHostSettings,
}) {
  showGrassBagSheet<void>(
    context,
    title: '连接电脑',
    icon: CupertinoIcons.desktopcomputer,
    preferredHeight: 580,
    bodyBuilder: (sheetCtx) {
      final t = GrassBagTokens.of(sheetCtx);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          RemoteHostConnectCard(
            showHeader: false,
            embeddedInSheet: true,
            connectImmediately: true,
            initiallyShowGuide: false,
            autoLaunchScanner: autoLaunchScanner,
            confirmBeforeConnect: confirmBeforeConnect,
            initialInput: initialInput,
            initialDiagnosis: initialDiagnosis,
            onConnectedHost: (_) {
              if (sheetCtx.mounted) {
                Navigator.of(sheetCtx).pop();
              }
              onConnected?.call();
            },
          ),
          if (onOpenHostSettings != null) ...[
            const SizedBox(height: 10),
            GrassBagSpringTap(
              enablePointerGlow: false,
              haptic: true,
              onTap: () {
                if (sheetCtx.mounted) Navigator.of(sheetCtx).pop();
                onOpenHostSettings();
              },
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(CupertinoIcons.slider_horizontal_3, size: 13.5, color: t.primary),
                    const SizedBox(width: 5),
                    Text(
                      '管理本机与全部主机',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: t.primary,
                      ),
                    ),
                    const SizedBox(width: 2),
                    Icon(
                      CupertinoIcons.chevron_right,
                      size: 12,
                      color: t.primary.withValues(alpha: 0.72),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ],
      );
    },
  );
}

/// Alias kept for existing call sites; opens the unified "连接电脑" pairing sheet.
void showQuickRemoteConnectSheet(
  BuildContext context, {
  String? initialInput,
  RemoteHostDiagnosis? initialDiagnosis,
  bool autoLaunchScanner = false,
  bool confirmBeforeConnect = false,
  VoidCallback? onConnected,
  VoidCallback? onOpenHostSettings,
}) =>
    showPairComputerSheet(
      context,
      initialInput: initialInput,
      initialDiagnosis: initialDiagnosis,
      autoLaunchScanner: autoLaunchScanner,
      confirmBeforeConnect: confirmBeforeConnect,
      onConnected: onConnected,
      onOpenHostSettings: onOpenHostSettings,
    );

/// Guided authorization sheet for remote Agent kernel hosts (supports both
/// dual-mode password/browser PKCE kernels and token/cookie/WebView kernels).
void showRemoteHostAuthSheet(
  BuildContext context,
  WidgetRef ref,
  ManagedHost host,
) {
  final hostKernel = KernelRegistry.resolve(host.kernelId);
  final supportsDualLogin =
      hostKernel.capabilities.passwordAuth || hostKernel.capabilities.browserPkceAuth;
  showGrassBagSheet<void>(
    context,
    title: supportsDualLogin
        ? '登录「${host.name}」'
        : '授权连接「${host.name}」',
    subtitle: supportsDualLogin
        ? '${hostKernel.descriptor.effectiveShortName} 远程凭证加密保存在系统保险库'
        : '验证一次后 30 天内免填',
    icon: CupertinoIcons.lock_shield_fill,
    bodyBuilder: (sheetCtx) => _RemoteHostAuthSheetBody(host: host),
  );
}

class _RemoteHostAuthSheetBody extends ConsumerStatefulWidget {
  const _RemoteHostAuthSheetBody({required this.host});
  final ManagedHost host;

  @override
  ConsumerState<_RemoteHostAuthSheetBody> createState() => _RemoteHostAuthSheetBodyState();
}

class _RemoteHostAuthSheetBodyState extends ConsumerState<_RemoteHostAuthSheetBody> {
  final TextEditingController _inputCtrl = TextEditingController();
  final TextEditingController _usernameCtrl = TextEditingController();
  final TextEditingController _passwordCtrl = TextEditingController();
  bool _submitting = false;
  bool _obscureToken = true;
  bool _obscurePassword = true;
  bool _showHelp = false;
  bool _showSessionTokenInput = false;
  String? _tokenError;
  Completer<void>? _activeAuthCancel;

  void _cancelActiveAuth() {
    final c = _activeAuthCancel;
    _activeAuthCancel = null;
    if (c != null && !c.isCompleted) {
      c.complete();
    }
    unawaited(GrassBagNativeBridge.instance.dismissAuthWebBrowser());
  }

  AgentKernelPort get _hostKernel => KernelRegistry.resolve(widget.host.kernelId);

  bool get _supportsDualLogin =>
      _hostKernel.capabilities.passwordAuth || _hostKernel.capabilities.browserPkceAuth;

  bool get _supportsWebLogin =>
      !kIsWeb &&
      !widget.host.isDesktopLanBridge &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.macOS);

  bool get _supportsQrScan =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  @override
  void initState() {
    super.initState();
    final savedUser = widget.host.authUsername?.trim();
    if (savedUser != null && savedUser.isNotEmpty) {
      _usernameCtrl.text = savedUser;
    }
  }

  @override
  void dispose() {
    _cancelActiveAuth();
    _inputCtrl.dispose();
    _usernameCtrl.dispose();
    _passwordCtrl.dispose();
    super.dispose();
  }

  Future<void> _submitDualPasswordLogin() async {
    if (_submitting) return;
    final user = _usernameCtrl.text.trim();
    final pwd = _passwordCtrl.text;
    if (user.isEmpty || pwd.isEmpty) {
      setState(() => _tokenError = '请输入账号和密码后再登录');
      return;
    }
    setState(() {
      _submitting = true;
      _tokenError = null;
    });
    try {
      final res = await ref.read(appProvider.notifier).loginRemoteHostWithPassword(
            rawInput: widget.host.address,
            kernelId: widget.host.kernelId,
            username: user,
            password: pwd,
            hostName: widget.host.name,
            allowBadCertificates: widget.host.allowBadCertificates,
            switchOnSuccess: true,
          );
      if (!mounted) return;
      if (res.connected) {
        Navigator.of(context).pop();
      } else {
        setState(() => _tokenError = res.diagnosis.message);
      }
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  Future<void> _submitDualBrowserLogin({bool inAppWebView = false}) async {
    if (_submitting) return;
    _cancelActiveAuth();
    final cancelCompleter = Completer<void>();
    _activeAuthCancel = cancelCompleter;
    setState(() {
      _submitting = true;
      _tokenError = null;
    });
    try {
      final res = await ref.read(appProvider.notifier).loginRemoteHostWithBrowser(
            rawInput: widget.host.address,
            kernelId: widget.host.kernelId,
            hostName: widget.host.name,
            allowBadCertificates: widget.host.allowBadCertificates,
            switchOnSuccess: true,
            cancelSignal: cancelCompleter.future,
            runInAppBrowser: inAppWebView
                ? (authUri, prefix) async {
                    if (!mounted) return null;
                    final callbackUrl = await Navigator.of(context).push<String>(
                      GrassBagPageRoute<String>(
                        builder: (_) => RemoteWebLoginPage(
                          hostName: widget.host.name,
                          baseAddress: authUri.toString(),
                          kernelId: widget.host.kernelId,
                          allowBadCertificates: widget.host.allowBadCertificates,
                          interceptRedirectPrefix: prefix,
                          statusHint: '请在应用内完成登录授权，通过后将自动返回',
                        ),
                      ),
                    );
                    if (callbackUrl == null || callbackUrl.trim().isEmpty) {
                      return null;
                    }
                    return Uri.tryParse(callbackUrl.trim());
                  }
                : null,
          );
      if (!mounted) return;
      if (res.connected) {
        Navigator.of(context).pop();
      } else if (!res.cancelled) {
        setState(() => _tokenError = res.diagnosis.message);
      }
    } catch (e) {
      if (mounted) {
        setState(
          () => _tokenError = GrassBagController.formatReadableError(e),
        );
      }
    } finally {
      if (identical(_activeAuthCancel, cancelCompleter)) {
        _activeAuthCancel = null;
      }
      if (mounted) setState(() => _submitting = false);
    }
  }

  Future<void> _submitDualSessionToken() async {
    if (_submitting) return;
    final tok = _inputCtrl.text.trim();
    if (tok.isEmpty) {
      setState(() => _tokenError = '请输入部署 Session Token');
      return;
    }
    setState(() {
      _submitting = true;
      _tokenError = null;
    });
    try {
      final res = await ref.read(appProvider.notifier).loginRemoteHostWithSessionToken(
            rawInput: widget.host.address,
            kernelId: widget.host.kernelId,
            sessionToken: tok,
            hostName: widget.host.name,
            allowBadCertificates: widget.host.allowBadCertificates,
            switchOnSuccess: true,
          );
      if (!mounted) return;
      if (res.connected) {
        Navigator.of(context).pop();
      } else {
        setState(() => _tokenError = res.diagnosis.message);
      }
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  static bool _looksLikePlainUrl(String value) {
    final lower = value.toLowerCase();
    return lower.startsWith('http://') ||
        lower.startsWith('https://') ||
        lower.startsWith('grassbag://') ||
        lower.startsWith('ws://') ||
        lower.startsWith('wss://');
  }

  Future<void> _scanQrAndSubmit() async {
    if (_submitting) return;
    final scanned = await Navigator.of(context).push<String>(
      GrassBagPageRoute<String>(builder: (_) => const QrPairScannerPage()),
    );
    if (!mounted || scanned == null || scanned.trim().isEmpty) return;
    final clean = scanned.trim();
    setState(() {
      _inputCtrl.text = clean;
      if (_looksLikePlainUrl(clean)) _obscureToken = false;
      _tokenError = null;
    });
    await _submitToken(clean);
  }

  Future<void> _pasteAndSubmit() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (!mounted) return;
    final raw = data?.text?.trim() ?? '';
    if (raw.isEmpty) {
      ref.read(appProvider.notifier).showToast('剪贴板为空，请先在电脑端复制启动链接或 Token', tone: ToastTone.info);
      return;
    }
    setState(() {
      _inputCtrl.text = raw;
      if (_looksLikePlainUrl(raw)) _obscureToken = false;
    });
    await _submitToken(raw);
  }

  Future<void> _submitToken(String raw) async {
    if (_submitting) return;
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      setState(() {
        _tokenError = '请先粘贴包含 token / 配对码的启动链接或输入令牌';
      });
      return;
    }
    final parsed = (trimmed.contains('://') ||
            trimmed.contains('token=') ||
            trimmed.startsWith('{'))
        ? parseRemoteHostInput(trimmed)
        : null;
    final parsedToken = parsed?.token?.trim();
    final parsedPairCode = parsed?.pairCode?.trim();
    if ((parsedToken == null || parsedToken.isEmpty) &&
        (parsedPairCode == null || parsedPairCode.isEmpty) &&
        _looksLikePlainUrl(trimmed)) {
      setState(() {
        _tokenError = '该链接未包含 ?token= 或配对码参数，请扫描二维码、复制完整链接或使用「App 内网页登录」';
      });
      return;
    }
    setState(() {
      _submitting = true;
      _tokenError = null;
    });
    try {
      final ctrl = ref.read(appProvider.notifier);
      if (parsedPairCode != null && parsedPairCode.isNotEmpty) {
        final res = await ctrl.connectRemoteInput(
          trimmed,
          name: widget.host.name,
          pairCode: parsedPairCode,
          allowBadCertificates: widget.host.allowBadCertificates,
        );
        if (!mounted) return;
        if (res.connected) {
          Navigator.of(context).pop();
        } else {
          setState(() {
            _tokenError = res.diagnosis.message.trim().isNotEmpty
                ? res.diagnosis.message.trim()
                : '配对码无效或已过期，请在电脑端重新生成二维码或复制最新链接';
          });
        }
        return;
      }
      // Pass the full raw link when present so `updateHostToken` can also refresh DHCP IP changes!
      await ctrl.updateHostToken(widget.host.id, trimmed, awaitConnect: true);
      if (!mounted) return;
      final latest = ref.read(appProvider).hosts.where((h) => h.id == widget.host.id).firstOrNull;
      if (latest != null && latest.isConnectedUsable) {
        Navigator.of(context).pop();
      } else {
        setState(() {
          final errMsg = latest?.lastError?.trim();
          _tokenError = (errMsg != null && errMsg.isNotEmpty)
              ? errMsg
              : '令牌无效或已过期，请从电脑端重新复制完整链接或使用网页登录';
        });
      }
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  Future<void> _openWebLogin() async {
    final nav = Navigator.of(context);
    final ctrl = ref.read(appProvider.notifier);
    nav.pop();
    final cookie = await nav.push<String>(
      GrassBagPageRoute<String>(
        builder: (_) => RemoteWebLoginPage(
          hostName: widget.host.name,
          baseAddress: widget.host.address,
          kernelId: widget.host.kernelId,
          allowBadCertificates: widget.host.allowBadCertificates,
        ),
      ),
    );
    if (cookie != null && cookie.trim().isNotEmpty) {
      await ctrl.updateHostCookie(widget.host.id, cookie, switchAndConnect: true);
    }
  }

  Widget _buildDualLoginBody(
    BuildContext context,
    GrassBagTokens t,
    GrassBagGlassTier tier,
  ) {
    final kernel = _hostKernel;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GrassBagStatusBanner(
          tone: GrassBagBannerTone.info,
          icon: CupertinoIcons.lock_shield_fill,
          title: '重新登录 ${kernel.descriptor.effectiveShortName}',
          message: '支持原生账号密码直连或浏览器 OAuth / OIDC 登录，令牌将加密存入系统保险库。',
          padding: const EdgeInsets.all(12),
          borderRadius: 16,
        ),
        const SizedBox(height: 12),
        if (kernel.capabilities.passwordAuth) ...[
          AutofillGroup(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                GrassBagTextField(
                  key: const ValueKey('auth-sheet-username-input'),
                  controller: _usernameCtrl,
                  placeholder: '用户名',
                  insideGlass: true,
                  autofillHints: const [AutofillHints.username],
                  textInputAction: TextInputAction.next,
                  fontSize: 13.5,
                  padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
                  onChanged: (_) {
                    if (_tokenError != null) setState(() => _tokenError = null);
                  },
                ),
                const SizedBox(height: 8),
                GrassBagTextField(
                  key: const ValueKey('auth-sheet-password-input'),
                  controller: _passwordCtrl,
                  placeholder: '密码',
                  insideGlass: true,
                  obscureText: _obscurePassword,
                  autofillHints: const [AutofillHints.password],
                  textInputAction: TextInputAction.done,
                  fontSize: 13.5,
                  padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
                  suffix: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => setState(() => _obscurePassword = !_obscurePassword),
                    child: SizedBox(
                      width: 34,
                      height: 34,
                      child: Center(
                        child: Icon(
                          _obscurePassword ? CupertinoIcons.eye : CupertinoIcons.eye_slash,
                          size: 15.5,
                          color: t.text3,
                        ),
                      ),
                    ),
                  ),
                  onChanged: (_) {
                    if (_tokenError != null) setState(() => _tokenError = null);
                  },
                  onSubmitted: (_) => _submitDualPasswordLogin(),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          GrassBagPrimaryGlassButton(
            key: const ValueKey('auth-sheet-password-submit-btn'),
            label: _submitting ? '正在登录…' : '账号密码登录',
            icon: CupertinoIcons.person_crop_circle_badge_checkmark,
            tier: tier,
            insideGlass: true,
            enabled: !_submitting,
            onTap: _submitting ? null : _submitDualPasswordLogin,
          ),
          const SizedBox(height: 8),
        ],
        if (kernel.capabilities.browserPkceAuth) ...[
          GrassBagSecondaryGlassButton(
            key: const ValueKey('auth-sheet-browser-login-btn'),
            label: _submitting ? '等待浏览器授权…' : '浏览器登录（OAuth / OIDC）',
            icon: CupertinoIcons.globe,
            tier: tier,
            insideGlass: true,
            accentForeground: true,
            enabled: !_submitting,
            onTap: _submitting ? null : () => _submitDualBrowserLogin(),
          ),
          if (_supportsWebLogin && !_submitting) ...[
            const SizedBox(height: 8),
            GrassBagSecondaryGlassButton(
              key: const ValueKey('auth-sheet-inapp-pkce-btn'),
              label: '应用内浏览器登录（免系统回跳）',
              icon: CupertinoIcons.device_phone_portrait,
              height: 36,
              tier: tier,
              insideGlass: true,
              onTap: () => _submitDualBrowserLogin(inAppWebView: true),
            ),
          ],
          if (_submitting) ...[
            const SizedBox(height: 8),
            GrassBagSecondaryGlassButton(
              key: const ValueKey('auth-sheet-cancel-btn'),
              label: '取消登录',
              icon: CupertinoIcons.xmark,
              height: 36,
              tier: tier,
              insideGlass: true,
              onTap: _cancelActiveAuth,
            ),
          ],
          const SizedBox(height: 8),
        ],
        Row(
          children: [
            if (_supportsWebLogin)
              Expanded(
                child: GrassBagSecondaryGlassButton(
                  key: const ValueKey('auth-sheet-proxy-webview-btn'),
                  label: '反代网页登录',
                  icon: CupertinoIcons.shield_lefthalf_fill,
                  height: 36,
                  tier: tier,
                  insideGlass: true,
                  enabled: !_submitting,
                  onTap: _submitting ? null : _openWebLogin,
                ),
              ),
            if (_supportsWebLogin) const SizedBox(width: 8),
            Expanded(
              child: GrassBagSecondaryGlassButton(
                key: const ValueKey('auth-sheet-toggle-token-btn'),
                label: _showSessionTokenInput ? '收起令牌登录' : 'Session Token',
                icon: CupertinoIcons.lock_fill,
                height: 36,
                tier: tier,
                insideGlass: true,
                enabled: !_submitting,
                onTap: () => setState(() => _showSessionTokenInput = !_showSessionTokenInput),
              ),
            ),
          ],
        ),
        if (_showSessionTokenInput) ...[
          const SizedBox(height: 10),
          GrassBagTextField(
            key: const ValueKey('auth-sheet-session-token-input'),
            controller: _inputCtrl,
            placeholder: '粘贴部署 Session Token',
            insideGlass: true,
            monospace: true,
            obscureText: _obscureToken,
            fontSize: 13,
            padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
            onSubmitted: (_) => _submitDualSessionToken(),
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
          ),
          const SizedBox(height: 8),
          GrassBagSecondaryGlassButton(
            label: _submitting ? '正在验证…' : '使用 Session Token 登录',
            icon: CupertinoIcons.checkmark_shield_fill,
            height: 38,
            tier: tier,
            insideGlass: true,
            enabled: !_submitting,
            onTap: _submitting ? null : _submitDualSessionToken,
          ),
        ],
        if (_tokenError != null) ...[
          const SizedBox(height: 8),
          Text(_tokenError!, style: TextStyle(fontSize: 12, color: t.err, height: 1.4)),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final tier = ref.watch(appProvider.select((s) => s.glassTier));
    final lanTokenPathHint = ref.watch(
      appProvider.select((s) => s.kernel.lanTokenPathHint),
    );
    final t = GrassBagTokens.of(context);
    if (_supportsDualLogin) {
      return _buildDualLoginBody(context, t, tier);
    }
    final isHtmlProxy = widget.host.isHtmlProxyAuth;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GrassBagStatusBanner(
          tone: GrassBagBannerTone.info,
          icon: CupertinoIcons.lock_shield_fill,
          title: isHtmlProxy ? '需要网页网关认证' : '已连通，等待授权',
          message: isHtmlProxy
              ? '完成网页登录后将自动保存 30 天会话凭证。'
              : '粘贴 dsh web 启动链接或桌面桥接 Token 即可接入。',
          padding: const EdgeInsets.all(12),
          borderRadius: 16,
        ),
        const SizedBox(height: 12),
        if (isHtmlProxy && _supportsWebLogin) ...[
          GrassBagPrimaryGlassButton(
            label: 'App 内网页登录',
            icon: CupertinoIcons.globe,
            tier: tier,
            insideGlass: true,
            onTap: _openWebLogin,
          ),
          const SizedBox(height: 10),
        ],
        GrassBagTextField(
          controller: _inputCtrl,
          placeholder: '粘贴 http://.../?token=... 或直接输入 Token',
          insideGlass: true,
          monospace: true,
          obscureText: _obscureToken,
          hasError: _tokenError != null,
          fontSize: 13,
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
          textInputAction: TextInputAction.done,
          suffix: Tooltip(
            message: _obscureToken ? '显示 Token' : '隐藏 Token',
            excludeFromSemantics: true,
            child: Semantics(
              button: true,
              label: _obscureToken ? '显示 Token' : '隐藏 Token',
              child: GrassBagSpringTap(
                haptic: true,
                pressedScale: 0.88,
                enablePointerGlow: false,
                onTap: () => setState(() => _obscureToken = !_obscureToken),
                child: SizedBox(
                  width: 34,
                  height: 34,
                  child: Center(
                    child: Icon(
                      _obscureToken ? CupertinoIcons.eye : CupertinoIcons.eye_slash,
                      size: 16,
                      color: t.text3,
                    ),
                  ),
                ),
              ),
            ),
          ),
          onChanged: (v) {
            final shouldReveal = _looksLikePlainUrl(v.trim());
            if (_tokenError != null || (shouldReveal && _obscureToken)) {
              setState(() {
                _tokenError = null;
                if (shouldReveal) _obscureToken = false;
              });
            }
          },
          onSubmitted: _submitToken,
        ),
        if (_tokenError != null) ...[
          const SizedBox(height: 6),
          Text(_tokenError!, style: TextStyle(fontSize: 12, color: t.err)),
        ],
        const SizedBox(height: 10),
        if (_supportsQrScan) ...[
          GrassBagSecondaryGlassButton(
            label: '扫电脑上的配对二维码',
            icon: CupertinoIcons.qrcode_viewfinder,
            tier: tier,
            insideGlass: true,
            accentForeground: true,
            enabled: !_submitting,
            onTap: _submitting ? null : _scanQrAndSubmit,
          ),
          const SizedBox(height: 8),
        ],
        Row(
          children: [
            Expanded(
              child: GrassBagSecondaryGlassButton(
                label: '粘贴剪贴板',
                icon: CupertinoIcons.doc_on_clipboard,
                tier: tier,
                insideGlass: true,
                accentForeground: true,
                enabled: !_submitting,
                onTap: _submitting ? null : _pasteAndSubmit,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: GrassBagPrimaryGlassButton(
                label: _submitting ? '验证中…' : '验证并连接',
                icon: CupertinoIcons.checkmark_shield_fill,
                tier: tier,
                insideGlass: true,
                enabled: !_submitting,
                onTap: _submitting ? null : () => _submitToken(_inputCtrl.text),
              ),
            ),
          ],
        ),
        if (!isHtmlProxy && _supportsWebLogin) ...[
          const SizedBox(height: 8),
          GrassBagSecondaryGlassButton(
            label: 'App 内网页登录（反代 / 认证）',
            icon: CupertinoIcons.globe,
            tier: tier,
            insideGlass: true,
            onTap: _openWebLogin,
          ),
        ],
        const SizedBox(height: 8),
        GrassBagSpringTap(
          pressedScale: 0.97,
          enablePointerGlow: false,
          haptic: true,
          onTap: () => setState(() => _showHelp = !_showHelp),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  _showHelp ? CupertinoIcons.chevron_up : CupertinoIcons.question_circle,
                  size: 13,
                  color: t.primary,
                ),
                const SizedBox(width: 4),
                Text(
                  _showHelp ? '收起获取方式' : '如何获取启动链接 / Token？',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: t.primary),
                ),
              ],
            ),
          ),
        ),
        GrassBagSmoothDisclosure(
          expanded: _showHelp,
          child: Padding(
            padding: const EdgeInsets.only(top: 6),
            child: GrassBagSheetSection(
              borderRadius: 16,
              padding: const EdgeInsets.all(12),
              children: [
                Text(
                  widget.host.isDesktopLanBridge
                      ? '令牌位于 $lanTokenPathHint；也可复制下方指令发给电脑端 AI 获取链接。'
                      : '在电脑端运行 dsh web --host <局域网IP> 复制含 ?token= 的链接，或发指令给电脑端 AI 生成。',
                  style: TextStyle(fontSize: 11.5, height: 1.44, color: t.text2),
                ),
                const SizedBox(height: 8),
                GrassBagSecondaryGlassButton(
                  label: '复制桌面端一键指令',
                  icon: CupertinoIcons.sparkles,
                  height: 36,
                  tier: tier,
                  insideGlass: true,
                  accentForeground: true,
                  onTap: () {
                    Clipboard.setData(
                      const ClipboardData(text: RemoteHostConnectCard.desktopGuiPrompt),
                    );
                    ref.read(appProvider.notifier).showToast(
                          '已复制一键指令，发给电脑端 DeepSeek Harness 即可获取链接',
                          tone: ToastTone.ok,
                        );
                  },
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 6),
        Text(
          '目标地址：${widget.host.address}',
          textAlign: TextAlign.center,
          style: TextStyle(fontFamily: 'monospace', fontSize: 11, color: t.text3),
        ),
      ],
    );
  }
}

String _normalizeDiffPath(String raw) {
  var p = raw.trim().replaceAll('\\', '/');
  while (p.startsWith('./')) {
    p = p.substring(2);
  }
  while (p.startsWith('/')) {
    p = p.substring(1);
  }
  return p;
}

WorkspaceDiffRecord? _matchDiffRecord(List<WorkspaceDiffRecord> diffs, String filePath) {
  if (diffs.isEmpty) return null;
  final normTarget = _normalizeDiffPath(filePath);
  for (final d in diffs) {
    if (d.path == filePath || _normalizeDiffPath(d.path) == normTarget) return d;
  }
  for (final d in diffs) {
    final normD = _normalizeDiffPath(d.path);
    if (normTarget.endsWith('/$normD') || normD.endsWith('/$normTarget')) return d;
  }
  return null;
}

void showDiffSheet(
  BuildContext context,
  String filePath, {
  WorkspaceDiffRecord? record,
  List<String>? scopedPaths,
}) {
  final cleanPath = filePath.trim();
  final segs = cleanPath.split(RegExp(r'[/\\]')).where((s) => s.isNotEmpty).toList();
  final baseName = segs.isNotEmpty ? segs.last : cleanPath;
  final prev = record?.previousPath;
  final sub = (prev != null && prev.isNotEmpty && prev != cleanPath)
      ? '$prev → $cleanPath'
      : cleanPath;
  showGrassBagSheet(
    context,
    title: baseName,
    subtitle: sub,
    icon: CupertinoIcons.doc_text_search,
    expandable: true,
    initialExpanded: true,
    wideLayout: true,
    scrollableBody: false,
    bodyBuilder: (ctx) => _DiffSheetBody(
      filePath: cleanPath,
      record: record,
      scopedPaths: scopedPaths,
    ),
  );
}

class _ParsedDiffRow {
  const _ParsedDiffRow({
    required this.kind,
    required this.oldNum,
    required this.newNum,
    required this.text,
    this.pairIndex,
  });

  /// `'+'`, `'-'`, `' '`, `'@'`, or `'~'` (git meta header)
  final String kind;
  final String oldNum;
  final String newNum;
  final String text;

  /// Optional paired counterpart index inside the parsed list for intra-line word diffing.
  final int? pairIndex;
}

class _DiffSheetBody extends ConsumerStatefulWidget {
  const _DiffSheetBody({
    required this.filePath,
    this.record,
    this.scopedPaths,
  });
  final String filePath;
  final WorkspaceDiffRecord? record;
  final List<String>? scopedPaths;

  @override
  ConsumerState<_DiffSheetBody> createState() => _DiffSheetBodyState();
}

class _DiffSheetBodyState extends ConsumerState<_DiffSheetBody> {
  static final RegExp _hunkRe = RegExp(r'^@@\s+-(\d+)(?:,\d+)?\s+\+(\d+)(?:,\d+)?\s+@@');
  static const int _kDiffLinePageSize = 500;

  final ScrollController _vScrollCtrl = ScrollController();
  final ScrollController _hScrollCtrl = ScrollController();

  late String _activePath;
  WorkspaceDiffRecord? _pinnedRecord;
  SelectedContent? _selectedDiffContent;
  bool _loading = false;
  bool _softWrap = false;
  bool _copiedFlash = false;
  Timer? _copyTimer;
  int _visibleLineCap = _kDiffLinePageSize;

  String? _cachedRawDiff;
  List<_ParsedDiffRow> _cachedLines = const [];
  List<int> _hunkRowIndices = const [];
  int _activeHunkIdx = 0;
  double _cachedMaxLinePx = 320.0;

  @override
  void initState() {
    super.initState();
    _activePath = widget.filePath;
    _pinnedRecord = widget.record;
    final initial = _pinnedRecord ??
        _matchDiffRecord(ref.read(appProvider).workspaceDiffs, _activePath);
    if (initial == null || (initial.unifiedDiff.isEmpty && !initial.binary)) {
      _loading = true;
      WidgetsBinding.instance.addPostFrameCallback((_) => _refreshDiffs());
    }
  }

  @override
  void dispose() {
    _copyTimer?.cancel();
    _vScrollCtrl.dispose();
    _hScrollCtrl.dispose();
    super.dispose();
  }

  Future<void> _refreshDiffs() async {
    if (mounted && !_loading) setState(() => _loading = true);
    try {
      await ref.read(appProvider.notifier).refreshWorkspaceDiffs(silent: true);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  static bool _isGitMetaHeader(String l) {
    return l.startsWith('diff ') ||
        l.startsWith('index ') ||
        l.startsWith('--- ') ||
        l.startsWith('+++ ') ||
        l.startsWith('old mode ') ||
        l.startsWith('new mode ') ||
        l.startsWith('deleted file mode ') ||
        l.startsWith('new file mode ') ||
        l.startsWith('copy from ') ||
        l.startsWith('copy to ') ||
        l.startsWith('rename from ') ||
        l.startsWith('rename to ') ||
        l.startsWith('similarity index ') ||
        l.startsWith('dissimilarity index ') ||
        l.startsWith('Binary files ') ||
        l.startsWith('GIT binary patch') ||
        l.startsWith(r'\ No newline');
  }

  void _ensureParsed(String rawDiff) {
    if (_cachedRawDiff == rawDiff) return;
    _cachedRawDiff = rawDiff;
    _visibleLineCap = _kDiffLinePageSize;
    _activeHunkIdx = 0;
    if (rawDiff.isEmpty) {
      _cachedLines = const [];
      _hunkRowIndices = const [];
      _cachedMaxLinePx = 280.0;
      return;
    }
    final rawLines = rawDiff.replaceAll('\r\n', '\n').split('\n');
    final lineLimit =
        rawLines.isNotEmpty && rawLines.last.isEmpty ? rawLines.length - 1 : rawLines.length;
    final parsed = <_ParsedDiffRow>[];
    final hunks = <int>[];
    var oldLine = 0;
    var newLine = 0;
    var inHunk = false;
    var maxPx = 240.0;

    for (var i = 0; i < lineLimit; i++) {
      final l = rawLines[i];
      final m = _hunkRe.firstMatch(l);
      _ParsedDiffRow row;
      if (m != null) {
        oldLine = int.tryParse(m.group(1) ?? '1') ?? 1;
        newLine = int.tryParse(m.group(2) ?? '1') ?? 1;
        inHunk = true;
        hunks.add(parsed.length);
        row = _ParsedDiffRow(kind: '@', oldNum: '', newNum: '', text: l);
      } else if (_isGitMetaHeader(l)) {
        row = _ParsedDiffRow(kind: '~', oldNum: '', newNum: '', text: l);
      } else if (l.startsWith('+')) {
        row = _ParsedDiffRow(
          kind: '+',
          oldNum: '',
          newNum: inHunk ? '${newLine++}' : '${i + 1}',
          text: l.substring(1),
        );
      } else if (l.startsWith('-')) {
        row = _ParsedDiffRow(
          kind: '-',
          oldNum: inHunk ? '${oldLine++}' : '${i + 1}',
          newNum: '',
          text: l.substring(1),
        );
      } else {
        final oStr = inHunk ? '${oldLine++}' : '${i + 1}';
        final nStr = inHunk ? '${newLine++}' : '${i + 1}';
        row = _ParsedDiffRow(
          kind: ' ',
          oldNum: oStr,
          newNum: nStr,
          text: l.startsWith(' ') ? l.substring(1) : l,
        );
      }
      parsed.add(row);
      final px = estimateMonospaceLinePx(row.text, fontSize: 11.5);
      if (px > maxPx) maxPx = px;
    }

    // Pair contiguous `-` block followed immediately by `+` block for intra-line word diffing!
    var idx = 0;
    while (idx < parsed.length) {
      if (parsed[idx].kind == '-') {
        final delStart = idx;
        while (idx < parsed.length && parsed[idx].kind == '-') {
          idx++;
        }
        final delEnd = idx;
        final addStart = idx;
        while (idx < parsed.length && parsed[idx].kind == '+') {
          idx++;
        }
        final addEnd = idx;
        final pairCount = math.min(delEnd - delStart, addEnd - addStart);
        for (var p = 0; p < pairCount; p++) {
          final di = delStart + p;
          final ai = addStart + p;
          final dr = parsed[di];
          final ar = parsed[ai];
          parsed[di] = _ParsedDiffRow(
            kind: dr.kind,
            oldNum: dr.oldNum,
            newNum: dr.newNum,
            text: dr.text,
            pairIndex: ai,
          );
          parsed[ai] = _ParsedDiffRow(
            kind: ar.kind,
            oldNum: ar.oldNum,
            newNum: ar.newNum,
            text: ar.text,
            pairIndex: di,
          );
        }
      } else {
        idx++;
      }
    }

    _cachedLines = parsed;
    _hunkRowIndices = hunks;
    _cachedMaxLinePx = maxPx.clamp(240.0, 9000.0);
  }

  void _jumpToHunk(int delta) {
    if (_hunkRowIndices.isEmpty) return;
    HapticFeedback.selectionClick();
    final next = (_activeHunkIdx + delta) % _hunkRowIndices.length;
    final targetIdx = next < 0 ? next + _hunkRowIndices.length : next;
    final rowIdx = _hunkRowIndices[targetIdx];
    setState(() {
      _activeHunkIdx = targetIdx;
      if (rowIdx >= _visibleLineCap) {
        _visibleLineCap = rowIdx + _kDiffLinePageSize;
      }
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_vScrollCtrl.hasClients) return;
      final rowExtent = math.max(
        22.0,
        MediaQuery.textScalerOf(context).scale(11.5) * 1.52 + 6.0,
      );
      final targetOffset = math.max(0.0, (rowIdx - 1) * rowExtent);
      _vScrollCtrl.animateTo(
        targetOffset.clamp(0.0, _vScrollCtrl.position.maxScrollExtent),
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      );
    });
  }

  void _switchToDiffRecord(WorkspaceDiffRecord nextRec) {
    HapticFeedback.selectionClick();
    setState(() {
      _activePath = nextRec.path;
      _pinnedRecord = nextRec;
      _cachedRawDiff = null;
      _copiedFlash = false;
    });
    if (_vScrollCtrl.hasClients) _vScrollCtrl.jumpTo(0);
    if (_hScrollCtrl.hasClients) _hScrollCtrl.jumpTo(0);
  }

  void _openFullFileSafely(String targetPath) {
    final hostCtx = grassBagNavigatorKey.currentContext;
    Navigator.of(context).pop();
    if (hostCtx != null && hostCtx.mounted) {
      scheduleMicrotask(() {
        if (hostCtx.mounted) {
          showWorkspaceFilePreviewSheet(hostCtx, path: targetPath);
        }
      });
    }
  }

  void _quoteDiffSnippetToChat(String snippet) {
    final trimmed = snippet.trim();
    if (trimmed.isEmpty) return;
    final formatted = trimmed.startsWith('```') ? trimmed : '```diff\n$trimmed\n```';
    ref.read(appProvider.notifier).insertComposerQuote(
          formatted,
          sourceLabel: _activePath,
        );
    GrassBagHaptics.selection();
    Navigator.of(context).pop();
  }

  String _extractHunkTextAtRow(int hunkHeaderIdx) {
    if (hunkHeaderIdx < 0 || hunkHeaderIdx >= _cachedLines.length) return '';
    final buf = StringBuffer();
    buf.writeln(_cachedLines[hunkHeaderIdx].text);
    var count = 0;
    for (var i = hunkHeaderIdx + 1; i < _cachedLines.length; i++) {
      final r = _cachedLines[i];
      if (r.kind == '@' || r.kind == '~') break;
      if (count >= 48) {
        buf.writeln('... (已截断其余行)');
        break;
      }
      final prefix = (r.kind == '+' || r.kind == '-') ? r.kind : ' ';
      buf.writeln('$prefix${r.text}');
      count++;
    }
    return buf.toString().trimRight();
  }

  @override
  Widget build(BuildContext context) {
    final allDiffs = ref.watch(appProvider.select((s) => s.workspaceDiffs));
    final scoped = widget.scopedPaths;
    final diffs = () {
      if (scoped == null || scoped.isEmpty) return allDiffs;
      final normSet = {for (final p in scoped) _normalizeDiffPath(p)};
      final filtered = [
        for (final d in allDiffs)
          if (normSet.contains(_normalizeDiffPath(d.path))) d,
      ];
      for (final p in scoped) {
        final np = _normalizeDiffPath(p);
        if (!filtered.any((d) => _normalizeDiffPath(d.path) == np)) {
          filtered.add(
            WorkspaceDiffRecord(
              path: p,
              added: 0,
              removed: 0,
              summary: '已修改',
              unifiedDiff: '',
            ),
          );
        }
      }
      return filtered.isNotEmpty ? filtered : allDiffs;
    }();
    final tier = ref.watch(appProvider.select((s) => s.glassTier));
    final matched = (_pinnedRecord != null && _pinnedRecord!.path == _activePath && _pinnedRecord!.unifiedDiff.isNotEmpty)
        ? _pinnedRecord
        : (_matchDiffRecord(allDiffs, _activePath) ?? _pinnedRecord);
    final rawDiff = matched?.unifiedDiff ?? '';
    _ensureParsed(rawDiff);
    final lines = _cachedLines;
    final added = matched?.added ?? 0;
    final removed = matched?.removed ?? 0;
    final isBinary = matched?.binary == true;
    final isOversized = matched?.oversized == true;
    final t = GrassBagTokens.of(context);

    final activeIdxInList = diffs.indexWhere(
      (d) => _normalizeDiffPath(d.path) == _normalizeDiffPath(_activePath),
    );
    final hasFileSwitcher = diffs.length > 1 && activeIdxInList >= 0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // ── Top compact diff toolbar ──────────────────────────────────────────
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            physics: const BouncingScrollPhysics(),
            child: Row(
              children: [
                if (hasFileSwitcher) ...[
                  GrassBagFresnelGlassSurface(
                    isPill: true,
                    innerWell: true,
                    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Semantics(
                          button: true,
                          enabled: activeIdxInList > 0,
                          label: '上一个改动文件',
                          child: GrassBagSpringTap(
                            enabled: activeIdxInList > 0,
                            haptic: true,
                            pressedScale: 0.88,
                            enablePointerGlow: false,
                            onTap: () {
                              if (activeIdxInList > 0) {
                                _switchToDiffRecord(diffs[activeIdxInList - 1]);
                              }
                            },
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 3),
                              child: Icon(
                                CupertinoIcons.chevron_left,
                                size: 13,
                                color: activeIdxInList > 0
                                    ? t.text2
                                    : t.text3.withValues(alpha: 0.35),
                              ),
                            ),
                          ),
                        ),
                        Text(
                          '${activeIdxInList + 1}/${diffs.length}',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            fontFeatures: const [FontFeature.tabularFigures()],
                            color: t.text2,
                          ),
                        ),
                        Semantics(
                          button: true,
                          enabled: activeIdxInList < diffs.length - 1,
                          label: '下一个改动文件',
                          child: GrassBagSpringTap(
                            enabled: activeIdxInList < diffs.length - 1,
                            haptic: true,
                            pressedScale: 0.88,
                            enablePointerGlow: false,
                            onTap: () {
                              if (activeIdxInList < diffs.length - 1) {
                                _switchToDiffRecord(diffs[activeIdxInList + 1]);
                              }
                            },
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 3),
                              child: Icon(
                                CupertinoIcons.chevron_right,
                                size: 13,
                                color: activeIdxInList < diffs.length - 1
                                    ? t.text2
                                    : t.text3.withValues(alpha: 0.35),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 6),
                ],
                GrassBagFresnelGlassSurface(
                  isPill: true,
                  innerWell: true,
                  tintColor: t.okSoft,
                  padding: const EdgeInsets.symmetric(horizontal: 7.5, vertical: 4),
                  child: Text(
                    '+$added',
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: t.ok,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                GrassBagFresnelGlassSurface(
                  isPill: true,
                  innerWell: true,
                  tintColor: t.errSoft,
                  padding: const EdgeInsets.symmetric(horizontal: 7.5, vertical: 4),
                  child: Text(
                    '-$removed',
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: t.err,
                    ),
                  ),
                ),
                if (_hunkRowIndices.length > 1) ...[
                  const SizedBox(width: 6),
                  GrassBagFresnelGlassSurface(
                    isPill: true,
                    innerWell: true,
                    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Semantics(
                          button: true,
                          label: '上一处改动',
                          child: GrassBagSpringTap(
                            haptic: true,
                            pressedScale: 0.88,
                            enablePointerGlow: false,
                            onTap: () => _jumpToHunk(-1),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 3),
                              child: Icon(CupertinoIcons.chevron_up, size: 12.5, color: t.text2),
                            ),
                          ),
                        ),
                        Text(
                          '${_activeHunkIdx + 1}/${_hunkRowIndices.length} 处',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            fontFeatures: const [FontFeature.tabularFigures()],
                            color: t.text2,
                          ),
                        ),
                        Semantics(
                          button: true,
                          label: '下一处改动',
                          child: GrassBagSpringTap(
                            haptic: true,
                            pressedScale: 0.88,
                            enablePointerGlow: false,
                            onTap: () => _jumpToHunk(1),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 3),
                              child: Icon(CupertinoIcons.chevron_down, size: 12.5, color: t.text2),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                if (lines.isNotEmpty) ...[
                  const SizedBox(width: 6),
                  GrassBagSpringTap(
                    pressedScale: 0.94,
                    haptic: true,
                    onTap: () => setState(() => _softWrap = !_softWrap),
                    child: GrassBagFresnelGlassSurface(
                      isPill: true,
                      innerWell: true,
                      interactive: true,
                      tintColor: _softWrap ? t.primarySoft : null,
                      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4.5),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            CupertinoIcons.text_alignleft,
                            size: 11.5,
                            color: _softWrap ? (t.isDark ? t.primaryHi : t.primary) : t.text2,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            _softWrap ? '自动换行' : '单行',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: _softWrap ? (t.isDark ? t.primaryHi : t.primary) : t.text2,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),

        // ── Main diff viewport ────────────────────────────────────────────────
        Expanded(
          child: _buildDiffViewport(
            context,
            t: t,
            tier: tier,
            lines: lines,
            isBinary: isBinary,
            isOversized: isOversized,
          ),
        ),

        // ── Load more lines bar ───────────────────────────────────────────────
        if (lines.length > _visibleLineCap) ...[
          const SizedBox(height: 8),
          GrassBagSecondaryGlassButton(
            label: '展开更多（剩余 ${lines.length - _visibleLineCap} 行）',
            icon: CupertinoIcons.chevron_down,
            height: 34,
            tier: tier,
            insideGlass: true,
            accentForeground: true,
            onTap: () => setState(() => _visibleLineCap += _kDiffLinePageSize),
          ),
        ],

        // ── Pinned footer actions ─────────────────────────────────────────────
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: GrassBagSecondaryGlassButton(
                label: '完整文件',
                icon: CupertinoIcons.doc_text,
                height: 38,
                tier: tier,
                insideGlass: true,
                onTap: () => _openFullFileSafely(_activePath),
              ),
            ),
            if (rawDiff.isNotEmpty) ...[
              const SizedBox(width: 8),
              Expanded(
                child: GrassBagSecondaryGlassButton(
                  label: '引用改动',
                  icon: CupertinoIcons.quote_bubble,
                  height: 38,
                  tier: tier,
                  insideGlass: true,
                  accentForeground: true,
                  onTap: () {
                    final selected = _selectedDiffContent?.plainText.trim() ?? '';
                    if (selected.isNotEmpty) {
                      _quoteDiffSnippetToChat(selected);
                      return;
                    }
                    final hunkSnippet = _hunkRowIndices.isNotEmpty
                        ? _extractHunkTextAtRow(
                            _hunkRowIndices[_activeHunkIdx.clamp(0, _hunkRowIndices.length - 1)],
                          )
                        : rawDiff;
                    _quoteDiffSnippetToChat(hunkSnippet.isNotEmpty ? hunkSnippet : rawDiff);
                  },
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: GrassBagPrimaryGlassButton(
                  label: _copiedFlash ? '已复制' : '复制 Diff',
                  icon: _copiedFlash ? CupertinoIcons.checkmark : CupertinoIcons.doc_on_doc,
                  height: 38,
                  tier: tier,
                  insideGlass: true,
                  onTap: () {
                    Clipboard.setData(ClipboardData(text: rawDiff));
                    ref.read(appProvider.notifier).showToast('已复制改动补丁');
                    _copyTimer?.cancel();
                    setState(() => _copiedFlash = true);
                    _copyTimer = Timer(const Duration(milliseconds: 1600), () {
                      if (mounted) setState(() => _copiedFlash = false);
                    });
                  },
                ),
              ),
            ],
          ],
        ),
      ],
    );
  }

  Widget _buildDiffViewport(
    BuildContext context, {
    required GrassBagTokens t,
    required GrassBagGlassTier tier,
    required List<_ParsedDiffRow> lines,
    required bool isBinary,
    required bool isOversized,
  }) {
    final diffTier = resolveAmbientGlassTier(context);
    final frame = CustomPaint(
      foregroundPainter: diffTier == GrassBagGlassTier.solid
          ? null
          : GrassBagFresnelRimPainter(
              isDark: t.isDark,
              borderRadius: 16,
              accent: t.isDark ? t.primaryHi : null,
              innerWell: true,
              frosted: diffTier == GrassBagGlassTier.frosted,
              paintTopSheen: false,
              strokeWidth: 0.82,
            ),
      child: ClipRSuperellipse(
        borderRadius: BorderRadius.circular(16),
        child: Container(
          decoration: ShapeDecoration(
            color: t.codeBg,
            shape: RoundedSuperellipseBorder(
              borderRadius: BorderRadius.circular(16),
              side: diffTier == GrassBagGlassTier.solid
                  ? BorderSide(
                      color: t.isDark ? Colors.white.withValues(alpha: 0.12) : t.sep,
                      width: 0.75,
                    )
                  : BorderSide.none,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Active file path header bar inside code box (updates when switching files!)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                color: t.codeBar,
                child: Row(
                  children: [
                    Icon(previewFileIcon(_activePath), size: 13, color: t.text3),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        _activePath,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 11.2,
                          fontWeight: FontWeight.w600,
                          color: t.text2,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: _buildDiffLinesContent(
                  context,
                  t: t,
                  tier: tier,
                  lines: lines,
                  isBinary: isBinary,
                  isOversized: isOversized,
                ),
              ),
            ],
          ),
        ),
      ),
    );
    return frame;
  }

  Widget _buildDiffLinesContent(
    BuildContext context, {
    required GrassBagTokens t,
    required GrassBagGlassTier tier,
    required List<_ParsedDiffRow> lines,
    required bool isBinary,
    required bool isOversized,
  }) {
    if (lines.isEmpty) {
      if (_loading) {
        return Center(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              GrassBagActivityIndicator(radius: 10, color: t.primary),
              const SizedBox(width: 10),
              Text('正在加载工作区 Git 差异…', style: TextStyle(fontSize: 13, color: t.text2)),
            ],
          ),
        );
      }
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                isBinary ? CupertinoIcons.doc_fill : CupertinoIcons.doc_text_search,
                size: 28,
                color: t.text3,
              ),
              const SizedBox(height: 8),
              Text(
                isBinary
                    ? '二进制文件变更，无法展示逐行文本差异。'
                    : (isOversized
                        ? '该文件 Diff 体积过大已被主机截断，建议直接查看完整文件。'
                        : '当前工作区未检测到该文件的详细 Unified Diff。'),
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12.5, height: 1.45, color: t.text3),
              ),
              const SizedBox(height: 12),
              GrassBagSecondaryGlassButton(
                label: '重新加载差异',
                icon: CupertinoIcons.refresh,
                height: 34,
                tier: tier,
                insideGlass: true,
                onTap: _refreshDiffs,
              ),
            ],
          ),
        ),
      );
    }

    final visibleCount = math.min(lines.length, _visibleLineCap);
    final textScale = MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 2.0);
    final singleColW = (32.0 * textScale).ceilToDouble().clamp(30.0, 56.0);
    final rowExtent = math.max(22.0, textScale * 11.5 * 1.52 + 6.0).ceilToDouble();

    final addBg = t.isDark ? const Color(0x241F9D63) : const Color(0x1B16A34A);
    final delBg = t.isDark ? const Color(0x28D14E4E) : const Color(0x18DC2626);
    final addEmphBg = t.isDark ? const Color(0x5222C55E) : const Color(0x4016A34A);
    final delEmphBg = t.isDark ? const Color(0x54EF4444) : const Color(0x3CDC2626);
    final hunkBg = t.isDark ? const Color(0x243B82F6) : const Color(0x162563EB);
    final addFg = t.isDark ? const Color(0xFF5DD199) : const Color(0xFF15803D);
    final delFg = t.isDark ? const Color(0xFFF08A84) : const Color(0xFFB91C1C);
    final hunkFg = t.isDark ? const Color(0xFF93C5FD) : const Color(0xFF1D4ED8);
    final mutedFg = t.text3;

    Widget buildDiffRow(int idx, {required bool wrap}) {
      final row = lines[idx];
      final baseStyle = TextStyle(
        fontFamily: 'monospace',
        fontSize: 11.5,
        height: 1.48,
        fontWeight: row.kind == '@' ? FontWeight.w600 : FontWeight.w400,
        color: row.kind == '@'
            ? hunkFg
            : (row.kind == '~' ? mutedFg : t.codeFg),
      );

      InlineSpan codeSpan;
      if (row.pairIndex != null && row.pairIndex! < lines.length) {
        final other = lines[row.pairIndex!];
        if (row.kind == '-') {
          codeSpan = computeIntraLineDiffSpans(
            oldText: row.text,
            newText: other.text,
            oldBaseStyle: baseStyle,
            newBaseStyle: baseStyle,
            oldEmphBg: delEmphBg,
            newEmphBg: addEmphBg,
          ).oldSpan;
        } else {
          codeSpan = computeIntraLineDiffSpans(
            oldText: other.text,
            newText: row.text,
            oldBaseStyle: baseStyle,
            newBaseStyle: baseStyle,
            oldEmphBg: delEmphBg,
            newEmphBg: addEmphBg,
          ).newSpan;
        }
      } else {
        codeSpan = TextSpan(text: expandTabs(row.text), style: baseStyle);
      }

      if (row.kind == '@') {
        return Container(
          color: hunkBg,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
          alignment: Alignment.centerLeft,
          child: Row(
            children: [
              Expanded(
                child: Text(
                  row.text,
                  maxLines: wrap ? null : 1,
                  softWrap: wrap,
                  overflow: wrap ? TextOverflow.clip : TextOverflow.ellipsis,
                  style: baseStyle,
                ),
              ),
              const SizedBox(width: 8),
              SelectionContainer.disabled(
                child: GrassBagSpringTap(
                  haptic: true,
                  pressedScale: 0.92,
                  enablePointerGlow: false,
                  onTap: () => _quoteDiffSnippetToChat(_extractHunkTextAtRow(idx)),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(CupertinoIcons.quote_bubble, size: 11, color: hunkFg),
                        const SizedBox(width: 3),
                        Text(
                          '引用此段',
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w600,
                            color: hunkFg,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      }

      return Container(
        color: switch (row.kind) {
          '+' => addBg,
          '-' => delBg,
          _ => Colors.transparent,
        },
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
        child: Row(
          crossAxisAlignment: wrap ? CrossAxisAlignment.start : CrossAxisAlignment.center,
          children: [
            SelectionContainer.disabled(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    width: singleColW,
                    child: Text(
                      row.oldNum,
                      textAlign: TextAlign.right,
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 10.2,
                        height: 1.48,
                        fontFeatures: const [FontFeature.tabularFigures()],
                        color: mutedFg.withValues(alpha: 0.72),
                      ),
                    ),
                  ),
                  const SizedBox(width: 5),
                  SizedBox(
                    width: singleColW,
                    child: Text(
                      row.newNum,
                      textAlign: TextAlign.right,
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 10.2,
                        height: 1.48,
                        fontFeatures: const [FontFeature.tabularFigures()],
                        color: mutedFg.withValues(alpha: 0.72),
                      ),
                    ),
                  ),
                  const SizedBox(width: 7),
                  SizedBox(
                    width: 12,
                    child: Text(
                      row.kind == '~' ? ' ' : row.kind,
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 11.5,
                        height: 1.48,
                        fontWeight: FontWeight.w700,
                        color: switch (row.kind) {
                          '+' => addFg,
                          '-' => delFg,
                          _ => mutedFg,
                        },
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: Text.rich(
                codeSpan,
                softWrap: wrap,
                maxLines: wrap ? null : 1,
                overflow: wrap ? TextOverflow.clip : TextOverflow.visible,
              ),
            ),
          ],
        ),
      );
    }

    final diffContextMenu = buildGrassBagSelectableContextMenuWithQuote(
      quoteLabel: '引用到对话',
      getSelectedText: () => _selectedDiffContent?.plainText ?? '',
      onQuoteSelectedText: _quoteDiffSnippetToChat,
    );

    if (_softWrap) {
      return SelectionArea(
        onSelectionChanged: (c) => _selectedDiffContent = c,
        contextMenuBuilder: diffContextMenu,
        child: MediaQuery.removePadding(
          context: context,
          removeTop: true,
          removeBottom: true,
          removeLeft: true,
          removeRight: true,
          child: Scrollbar(
            controller: _vScrollCtrl,
            notificationPredicate: (n) => n.metrics.axis == Axis.vertical,
            child: ListView.builder(
              controller: _vScrollCtrl,
              padding: const EdgeInsets.symmetric(vertical: 6),
              itemCount: visibleCount,
              physics: const BouncingScrollPhysics(),
              itemBuilder: (_, idx) => buildDiffRow(idx, wrap: true),
            ),
          ),
        ),
      );
    }

    return LayoutBuilder(
      builder: (ctx, box) {
        final gutterTotal = singleColW * 2 + 42.0;
        final desiredW = (_cachedMaxLinePx * textScale) + gutterTotal + 24.0;
        final effectiveW = math.max(box.maxWidth.isFinite ? box.maxWidth : 320.0, desiredW);
        // SelectionArea strictly OUTSIDE horizontal scroller for clean Android swipe!
        // Vertical Scrollbar hoisted OUTSIDE horizontal scroll so it stays pinned at viewport edge!
        return SelectionArea(
          onSelectionChanged: (c) => _selectedDiffContent = c,
          contextMenuBuilder: diffContextMenu,
          child: MediaQuery.removePadding(
            context: ctx,
            removeTop: true,
            removeBottom: true,
            removeLeft: true,
            removeRight: true,
            child: Scrollbar(
              controller: _vScrollCtrl,
              notificationPredicate: (n) => n.metrics.axis == Axis.vertical,
              child: Scrollbar(
                controller: _hScrollCtrl,
                notificationPredicate: (n) => n.metrics.axis == Axis.horizontal,
                child: SingleChildScrollView(
                  controller: _hScrollCtrl,
                  scrollDirection: Axis.horizontal,
                  physics: const BouncingScrollPhysics(),
                  child: SizedBox(
                    width: effectiveW.clamp(280.0, 12000.0),
                    height: box.maxHeight,
                    child: ListView.builder(
                      controller: _vScrollCtrl,
                      padding: const EdgeInsets.fromLTRB(0, 6, 0, 14),
                      itemCount: visibleCount,
                      itemExtent: rowExtent,
                      cacheExtent: 360,
                      physics: const BouncingScrollPhysics(),
                      itemBuilder: (_, idx) => buildDiffRow(idx, wrap: false),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

void showCommandOutputSheet(
  BuildContext context, {
  required String command,
  required bool failed,
  String? outputText,
  VoidCallback? onOpenTerminal,
  String? title,
  String? subtitle,
}) {
  showGrassBagSheet(
    context,
    title: title ?? '命令输出',
    subtitle: subtitle ?? (failed ? '执行返回非零状态' : '命令执行结果'),
    icon: failed
        ? CupertinoIcons.exclamationmark_triangle_fill
        : CupertinoIcons.chevron_left_slash_chevron_right,
    iconColor: failed ? GrassBagTokens.of(context).err : GrassBagTokens.of(context).primary,
    expandable: true,
    initialExpanded: true,
    wideLayout: true,
    scrollableBody: false,
    bodyBuilder: (_) => _CommandOutputSheetBody(
      command: command,
      failed: failed,
      outputText: outputText ?? '',
      onOpenTerminal: onOpenTerminal,
    ),
  );
}

class _CommandOutputSheetBody extends ConsumerStatefulWidget {
  const _CommandOutputSheetBody({
    required this.command,
    required this.failed,
    required this.outputText,
    this.onOpenTerminal,
  });

  final String command;
  final bool failed;
  final String outputText;
  final VoidCallback? onOpenTerminal;

  @override
  ConsumerState<_CommandOutputSheetBody> createState() => _CommandOutputSheetBodyState();
}

class _CommandOutputSheetBodyState extends ConsumerState<_CommandOutputSheetBody> {
  final ScrollController _vCtrl = ScrollController();
  final ScrollController _hCtrl = ScrollController();
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode();

  late final List<String> _rawLines;
  late final List<String> _plainLines;
  late final List<int> _errorIndices;
  late final String _cleanFullText;
  late final double _maxLinePx;

  bool _expandCommand = false;
  bool _onlyErrors = false;
  bool _softWrap = true;
  bool _showSearch = false;
  bool _copiedFlash = false;
  bool _atBottom = false;
  SelectedContent? _selectedLogContent;
  Timer? _copyTimer;

  String _searchQuery = '';
  List<int> _searchMatches = const [];
  int _activeMatchCursor = 0;

  @override
  void initState() {
    super.initState();
    final trimmed = widget.outputText.trimRight();
    if (trimmed.isEmpty) {
      _rawLines = const ['（暂无标准输出）'];
      _plainLines = const ['（暂无标准输出）'];
      _cleanFullText = '';
    } else {
      final norm = trimmed.replaceAll('\r\n', '\n');
      _rawLines = norm.split('\n');
      _plainLines = _rawLines.map(stripAnsiAndControl).toList(growable: false);
      _cleanFullText = _plainLines.join('\n');
    }
    final errs = <int>[];
    var maxPx = 240.0;
    for (var i = 0; i < _plainLines.length; i++) {
      if (isErrorLogLine(_plainLines[i])) errs.add(i);
      final px = estimateMonospaceLinePx(_plainLines[i], fontSize: 11.8);
      if (px > maxPx) maxPx = px;
    }
    _errorIndices = errs;
    _maxLinePx = maxPx.clamp(240.0, 9600.0);
    _vCtrl.addListener(_onVerticalScroll);
  }

  void _onVerticalScroll() {
    if (!_vCtrl.hasClients) return;
    final pos = _vCtrl.position;
    final nearBottom = pos.maxScrollExtent > 24 && pos.pixels >= pos.maxScrollExtent - 28;
    if (nearBottom != _atBottom && mounted) {
      setState(() => _atBottom = nearBottom);
    }
  }

  @override
  void dispose() {
    _copyTimer?.cancel();
    _vCtrl.removeListener(_onVerticalScroll);
    _vCtrl.dispose();
    _hCtrl.dispose();
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  List<int> get _visibleIndices =>
      _onlyErrors ? _errorIndices : List<int>.generate(_rawLines.length, (i) => i);

  void _recomputeSearch() {
    final q = _searchQuery.trim().toLowerCase();
    if (q.isEmpty) {
      _searchMatches = const [];
      _activeMatchCursor = 0;
      return;
    }
    final visible = _visibleIndices;
    final hits = <int>[];
    for (var vi = 0; vi < visible.length; vi++) {
      if (_plainLines[visible[vi]].toLowerCase().contains(q)) {
        hits.add(vi);
      }
    }
    _searchMatches = hits;
    if (hits.isEmpty || _activeMatchCursor >= hits.length) {
      _activeMatchCursor = 0;
    }
  }

  void _jumpToMatch(int delta) {
    if (_searchMatches.isEmpty) return;
    HapticFeedback.selectionClick();
    final next = (_activeMatchCursor + delta) % _searchMatches.length;
    setState(() {
      _activeMatchCursor = next < 0 ? next + _searchMatches.length : next;
    });
    final visIdx = _searchMatches[_activeMatchCursor];
    if (_vCtrl.hasClients) {
      final estExtent = math.max(20.0, MediaQuery.textScalerOf(context).scale(11.8) * 1.54);
      final offset = math.max(0.0, (visIdx - 2) * estExtent);
      _vCtrl.animateTo(
        offset.clamp(0.0, _vCtrl.position.maxScrollExtent),
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOutCubic,
      );
    }
  }

  void _jumpTopOrBottom() {
    if (!_vCtrl.hasClients) return;
    HapticFeedback.selectionClick();
    final target = _atBottom ? 0.0 : _vCtrl.position.maxScrollExtent;
    _vCtrl.animateTo(
      target,
      duration: const Duration(milliseconds: 240),
      curve: Curves.easeOutCubic,
    );
  }

  void _quoteLogToChat([String? explicitSnippet]) {
    final direct = (explicitSnippet ?? _selectedLogContent?.plainText ?? '').trim();
    String snippet = direct;
    if (snippet.isEmpty) {
      if (_onlyErrors && _errorIndices.isNotEmpty) {
        snippet = _errorIndices.take(36).map((i) => _plainLines[i]).join('\n');
      } else if (widget.failed && _errorIndices.isNotEmpty) {
        snippet = _errorIndices.take(36).map((i) => _plainLines[i]).join('\n');
      } else {
        final start = math.max(0, _plainLines.length - 40);
        snippet = _plainLines.sublist(start).join('\n');
      }
    }
    snippet = snippet.trim();
    if (snippet.isEmpty) snippet = widget.command.trim();
    if (snippet.isEmpty) return;
    final cmdHeader = widget.command.trim().isNotEmpty ? '\$ ${widget.command.trim()}\n' : '';
    final formatted = '```text\n$cmdHeader$snippet\n```';
    ref.read(appProvider.notifier).insertComposerQuote(
          formatted,
          sourceLabel: widget.command.trim().isNotEmpty ? widget.command.trim() : '命令输出',
        );
    GrassBagHaptics.selection();
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final tier = ref.watch(appProvider.select((s) => s.glassTier));
    final visible = _visibleIndices;
    final activeMatchVisIdx = _searchMatches.isNotEmpty
        ? _searchMatches[_activeMatchCursor.clamp(0, _searchMatches.length - 1)]
        : -1;
    final matchBg = t.isDark ? const Color(0xCC9A6700) : const Color(0xFFFFE58F);
    final matchFg = t.isDark ? Colors.white : const Color(0xFF1F2937);

    return PopScope(
      canPop: !_showSearch,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _showSearch) {
          setState(() {
            _showSearch = false;
            _searchCtrl.clear();
            _searchQuery = '';
            _recomputeSearch();
          });
        }
      },
      child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // ── Compact log toolbar ───────────────────────────────────────────────
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            physics: const BouncingScrollPhysics(),
            child: Row(
              children: [
                GrassBagFresnelGlassSurface(
                  isPill: true,
                  innerWell: true,
                  padding: const EdgeInsets.symmetric(horizontal: 8.5, vertical: 4.5),
                  child: Text(
                    _onlyErrors
                        ? '${_errorIndices.length} / ${_rawLines.length} 错误行'
                        : '${_rawLines.length} 行',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      fontFeatures: const [FontFeature.tabularFigures()],
                      color: t.text2,
                    ),
                  ),
                ),
                if (_errorIndices.isNotEmpty) ...[
                  const SizedBox(width: 6),
                  GrassBagSpringTap(
                    pressedScale: 0.94,
                    haptic: true,
                    onTap: () => setState(() {
                      _onlyErrors = !_onlyErrors;
                      _recomputeSearch();
                    }),
                    child: GrassBagFresnelGlassSurface(
                      isPill: true,
                      innerWell: true,
                      interactive: true,
                      tintColor: _onlyErrors ? t.errSoft : null,
                      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4.5),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            CupertinoIcons.exclamationmark_circle,
                            size: 11.5,
                            color: _onlyErrors ? t.err : t.text2,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            '仅看错误 (${_errorIndices.length})',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: _onlyErrors ? t.err : t.text2,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
                const SizedBox(width: 6),
                GrassBagSpringTap(
                  pressedScale: 0.94,
                  haptic: true,
                  onTap: () {
                    setState(() {
                      _showSearch = !_showSearch;
                      if (!_showSearch) {
                        _searchQuery = '';
                        _searchCtrl.clear();
                        _recomputeSearch();
                      }
                    });
                    if (_showSearch) {
                      WidgetsBinding.instance.addPostFrameCallback((_) {
                        if (mounted) _searchFocus.requestFocus();
                      });
                    }
                  },
                  child: GrassBagFresnelGlassSurface(
                    isPill: true,
                    innerWell: true,
                    interactive: true,
                    tintColor: _showSearch ? t.primarySoft : null,
                    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4.5),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          CupertinoIcons.search,
                          size: 11.5,
                          color: _showSearch ? (t.isDark ? t.primaryHi : t.primary) : t.text2,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          '查找',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: _showSearch ? (t.isDark ? t.primaryHi : t.primary) : t.text2,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                GrassBagSpringTap(
                  pressedScale: 0.94,
                  haptic: true,
                  onTap: _jumpTopOrBottom,
                  child: GrassBagFresnelGlassSurface(
                    isPill: true,
                    innerWell: true,
                    interactive: true,
                    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4.5),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _atBottom ? CupertinoIcons.arrow_up_to_line : CupertinoIcons.arrow_down_to_line,
                          size: 11.5,
                          color: t.text2,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          _atBottom ? '回到顶部' : '直达底部',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: t.text2,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                GrassBagSpringTap(
                  pressedScale: 0.94,
                  haptic: true,
                  onTap: () => setState(() => _softWrap = !_softWrap),
                  child: GrassBagFresnelGlassSurface(
                    isPill: true,
                    innerWell: true,
                    interactive: true,
                    tintColor: _softWrap ? t.primarySoft : null,
                    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4.5),
                    child: Text(
                      _softWrap ? '自动换行' : '单行',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: _softWrap ? (t.isDark ? t.primaryHi : t.primary) : t.text2,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),

        // ── Collapsible search bar ────────────────────────────────────────────
        if (_showSearch)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              children: [
                Expanded(
                  child: GrassBagTextField(
                    controller: _searchCtrl,
                    focusNode: _searchFocus,
                    placeholder: '搜索输出日志…',
                    insideGlass: true,
                    fontSize: 12.5,
                    padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7.5),
                    onChanged: (v) {
                      setState(() {
                        _searchQuery = v;
                        _activeMatchCursor = 0;
                        _recomputeSearch();
                      });
                      if (_searchMatches.isNotEmpty) _jumpToMatch(0);
                    },
                    onSubmitted: (_) => _jumpToMatch(1),
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  _searchQuery.trim().isEmpty
                      ? ''
                      : (_searchMatches.isEmpty
                          ? '0 匹配'
                          : '${_activeMatchCursor + 1}/${_searchMatches.length}'),
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: _searchMatches.isEmpty && _searchQuery.trim().isNotEmpty
                        ? t.warn
                        : t.text3,
                  ),
                ),
                const SizedBox(width: 4),
                Semantics(
                  button: true,
                  label: '上一个匹配',
                  child: GrassBagSpringTap(
                    haptic: true,
                    pressedScale: 0.88,
                    enablePointerGlow: false,
                    onTap: () => _jumpToMatch(-1),
                    child: GrassBagFresnelGlassSurface(
                      isCircle: true,
                      innerWell: true,
                      width: 32,
                      height: 32,
                      alignment: Alignment.center,
                      child: Icon(CupertinoIcons.chevron_up, size: 13, color: t.text2),
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                Semantics(
                  button: true,
                  label: '下一个匹配',
                  child: GrassBagSpringTap(
                    haptic: true,
                    pressedScale: 0.88,
                    enablePointerGlow: false,
                    onTap: () => _jumpToMatch(1),
                    child: GrassBagFresnelGlassSurface(
                      isCircle: true,
                      innerWell: true,
                      width: 32,
                      height: 32,
                      alignment: Alignment.center,
                      child: Icon(CupertinoIcons.chevron_down, size: 13, color: t.text2),
                    ),
                  ),
                ),
              ],
            ),
          ),

        // ── Main ANSI & semantic log viewport ─────────────────────────────────
        Expanded(
          child: CustomPaint(
            foregroundPainter: tier == GrassBagGlassTier.solid
                ? null
                : GrassBagFresnelRimPainter(
                    isDark: t.isDark,
                    borderRadius: 16,
                    accent: widget.failed ? t.err : t.primaryHi,
                    innerWell: true,
                    frosted: tier == GrassBagGlassTier.frosted,
                    paintTopSheen: false,
                    strokeWidth: 0.85,
                  ),
            child: ClipRSuperellipse(
              borderRadius: BorderRadius.circular(16),
              child: Container(
                decoration: ShapeDecoration(
                  color: t.codeBg,
                  shape: RoundedSuperellipseBorder(
                    borderRadius: BorderRadius.circular(16),
                    side: tier == GrassBagGlassTier.solid
                        ? BorderSide(
                            color: widget.failed
                                ? t.err.withValues(alpha: t.isDark ? 0.34 : 0.28)
                                : (t.isDark ? Colors.white.withValues(alpha: 0.12) : t.sep),
                            width: 0.75,
                          )
                        : BorderSide.none,
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // Expandable & copyable command header
                    if (widget.command.trim().isNotEmpty)
                      GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => setState(() => _expandCommand = !_expandCommand),
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                          color: t.codeBar,
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Padding(
                                padding: const EdgeInsets.only(top: 4),
                                child: Container(
                                  width: 6.5,
                                  height: 6.5,
                                  decoration: BoxDecoration(
                                    color: widget.failed ? t.err : t.ok,
                                    shape: BoxShape.circle,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  '\$ ${widget.command}',
                                  maxLines: _expandCommand ? 8 : 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontFamily: 'monospace',
                                    fontSize: 11.4,
                                    height: 1.4,
                                    fontWeight: FontWeight.w600,
                                    color: t.isDark ? t.primaryHi : t.primary,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 4),
                              Semantics(
                                button: true,
                                label: '复制命令',
                                child: GrassBagSpringTap(
                                  haptic: true,
                                  pressedScale: 0.88,
                                  enablePointerGlow: false,
                                  onTap: () {
                                    Clipboard.setData(ClipboardData(text: widget.command));
                                    ref.read(appProvider.notifier).showToast('已复制命令');
                                  },
                                  child: Padding(
                                    padding: const EdgeInsets.all(4),
                                    child: Icon(CupertinoIcons.doc_on_doc, size: 13.5, color: t.text3),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    Expanded(
                      child: visible.isEmpty
                          ? Center(
                              child: Text(
                                '未检测到明显错误行，可关闭「仅看错误」查看完整日志',
                                style: TextStyle(fontSize: 12.5, color: t.text3),
                              ),
                            )
                          : LayoutBuilder(
                              builder: (ctx, box) {
                                final digits = math.max(2, _rawLines.length.toString().length);
                                final gutterW =
                                    (digits * MediaQuery.textScalerOf(ctx).scale(7.0) + 14.0)
                                        .ceilToDouble()
                                        .clamp(30.0, 74.0);
                                final errFg = t.isDark ? const Color(0xFFFF8582) : t.err;
                                final warnFg = t.isDark ? const Color(0xFFFBBF24) : t.warn;
                                final okFg = t.isDark ? const Color(0xFF6EE7B7) : t.ok;
                                final accFg = t.isDark ? const Color(0xFF93C5FD) : t.primary;

                                Widget buildLogRow(int visIdx, {required bool wrap}) {
                                  final realIdx = visible[visIdx];
                                  final isSearchRow = visIdx == activeMatchVisIdx;
                                  final span = buildAnsiOrLogLineSpan(
                                    _rawLines[realIdx],
                                    isDark: t.isDark,
                                    fontSize: 11.8,
                                    height: 1.48,
                                    defaultColor: t.codeFg,
                                    errColor: errFg,
                                    warnColor: warnFg,
                                    okColor: okFg,
                                    accentColor: accFg,
                                    searchQuery: _searchQuery,
                                    matchBg: matchBg,
                                    matchFg: matchFg,
                                  );
                                  return Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 1),
                                    color: isSearchRow
                                        ? t.warn.withValues(alpha: t.isDark ? 0.22 : 0.16)
                                        : null,
                                    child: Row(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        SelectionContainer.disabled(
                                          child: SizedBox(
                                            width: gutterW,
                                            child: Padding(
                                              padding: const EdgeInsets.only(right: 10),
                                              child: Text(
                                                '${realIdx + 1}',
                                                textAlign: TextAlign.right,
                                                style: TextStyle(
                                                  fontFamily: 'monospace',
                                                  fontSize: 10.2,
                                                  height: 1.48,
                                                  fontFeatures: const [FontFeature.tabularFigures()],
                                                  color: t.text3.withValues(alpha: 0.50),
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                        Expanded(
                                          child: Text.rich(
                                            span,
                                            softWrap: wrap,
                                            maxLines: wrap ? null : 1,
                                            overflow:
                                                wrap ? TextOverflow.clip : TextOverflow.visible,
                                          ),
                                        ),
                                      ],
                                    ),
                                  );
                                }

                                final logContextMenu = buildGrassBagSelectableContextMenuWithQuote(
                                  quoteLabel: '引用到对话',
                                  getSelectedText: () => _selectedLogContent?.plainText ?? '',
                                  onQuoteSelectedText: _quoteLogToChat,
                                );

                                if (_softWrap) {
                                  return SelectionArea(
                                    onSelectionChanged: (c) => _selectedLogContent = c,
                                    contextMenuBuilder: logContextMenu,
                                    child: MediaQuery.removePadding(
                                      context: context,
                                      removeTop: true,
                                      removeBottom: true,
                                      removeLeft: true,
                                      removeRight: true,
                                      child: Scrollbar(
                                        controller: _vCtrl,
                                        notificationPredicate: (n) => n.metrics.axis == Axis.vertical,
                                        child: ListView.builder(
                                          controller: _vCtrl,
                                          padding: const EdgeInsets.symmetric(vertical: 8),
                                          itemCount: visible.length,
                                          physics: const BouncingScrollPhysics(),
                                          itemBuilder: (_, vi) => buildLogRow(vi, wrap: true),
                                        ),
                                      ),
                                    ),
                                  );
                                }

                                final availW = box.maxWidth.isFinite ? box.maxWidth : 320.0;
                                final contentW = math.max(availW, _maxLinePx + gutterW + 36.0);
                                return SelectionArea(
                                  onSelectionChanged: (c) => _selectedLogContent = c,
                                  contextMenuBuilder: logContextMenu,
                                  child: MediaQuery.removePadding(
                                    context: context,
                                    removeTop: true,
                                    removeBottom: true,
                                    removeLeft: true,
                                    removeRight: true,
                                    child: Scrollbar(
                                      controller: _vCtrl,
                                      notificationPredicate: (n) => n.metrics.axis == Axis.vertical,
                                      child: Scrollbar(
                                        controller: _hCtrl,
                                        notificationPredicate: (n) => n.metrics.axis == Axis.horizontal,
                                        child: SingleChildScrollView(
                                          controller: _hCtrl,
                                          scrollDirection: Axis.horizontal,
                                          physics: const BouncingScrollPhysics(),
                                          child: SizedBox(
                                            width: contentW.clamp(280.0, 12000.0),
                                            height: box.maxHeight,
                                            child: ListView.builder(
                                              controller: _vCtrl,
                                              padding: const EdgeInsets.fromLTRB(0, 8, 0, 14),
                                              itemCount: visible.length,
                                              physics: const BouncingScrollPhysics(),
                                              itemBuilder: (_, vi) => buildLogRow(vi, wrap: false),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                );
                              },
                            ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),

        // ── Pinned Footer Actions ─────────────────────────────────────────────
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: GrassBagSecondaryGlassButton(
                label: _copiedFlash ? '已复制' : '复制输出',
                icon: _copiedFlash ? CupertinoIcons.checkmark : CupertinoIcons.doc_on_doc,
                height: 38,
                tier: tier,
                insideGlass: true,
                onTap: () {
                  final copyPayload =
                      _cleanFullText.isEmpty ? widget.command : _cleanFullText;
                  Clipboard.setData(ClipboardData(text: copyPayload));
                  ref.read(appProvider.notifier).showToast('已复制干净输出（已去除控制符）', tone: ToastTone.ok);
                  _copyTimer?.cancel();
                  setState(() => _copiedFlash = true);
                  _copyTimer = Timer(const Duration(milliseconds: 1600), () {
                    if (mounted) setState(() => _copiedFlash = false);
                  });
                },
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: GrassBagSecondaryGlassButton(
                label: widget.failed ? '引用排查' : '引用到对话',
                icon: CupertinoIcons.quote_bubble,
                height: 38,
                tier: tier,
                insideGlass: true,
                accentForeground: true,
                onTap: () => _quoteLogToChat(),
              ),
            ),
            if (widget.onOpenTerminal != null) ...[
              const SizedBox(width: 8),
              Expanded(
                child: GrassBagPrimaryGlassButton(
                  label: '在终端打开',
                  icon: CupertinoIcons.chevron_left_slash_chevron_right,
                  height: 38,
                  tier: tier,
                  insideGlass: true,
                  onTap: () {
                    Navigator.of(context).pop();
                    widget.onOpenTerminal!();
                  },
                ),
              ),
            ],
          ],
        ),
      ],
    ),
    );
  }
}

class _SheetOptionRow extends StatelessWidget {
  const _SheetOptionRow({
    required this.icon,
    required this.iconColor,
    required this.title,
    this.subtitle,
    required this.selected,
    required this.onTap,
    this.badge,
    this.titleBadge,
    this.warnTone = false,
    this.monoSubtitle = false,
    this.trailingExtra,
    this.tonalSelectionOnly = false,
  });

  final IconData icon;
  final Color iconColor;
  final String title;
  final String? subtitle;
  final bool selected;
  final VoidCallback onTap;
  final String? badge;
  final Widget? titleBadge;
  final bool warnTone;
  final bool monoSubtitle;
  final Widget? trailingExtra;
  final bool tonalSelectionOnly;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final accent = warnTone ? t.warn : t.primary;

    final row = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
      child: GrassBagSpringTap(
        onTap: onTap,
        pressedScale: 0.985,
        haptic: true,
        borderRadius: 12,
        child: AnimatedContainer(
          duration: GrassBagMotion.duration(context, const Duration(milliseconds: 200)),
          curve: Curves.easeOutCubic,
          decoration: ShapeDecoration(
          // Always supply a pure `color` (never toggle color <-> gradient) so
          // `ShapeDecoration.lerp` transitions smoothly without diagonal sheen
          // or muddy dark tint inside the concentric `GrassBagSheetSection` well.
          color: selected
              ? accent.withValues(alpha: t.isDark ? 0.15 : 0.09)
              : accent.withValues(alpha: 0.0),
          shape: RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(12),
          ),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10.5),
        child: Row(
          children: [
            GrassBagSquircleIcon(
              icon: icon,
              color: iconColor,
              size: 36,
              iconSize: 17,
              filled: selected,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14.5,
                            fontWeight: selected && tonalSelectionOnly ? FontWeight.w700 : FontWeight.w600,
                            letterSpacing: -0.2,
                            color: t.text,
                          ),
                        ),
                      ),
                      if (titleBadge != null) ...[
                        const SizedBox(width: 6),
                        titleBadge!,
                      ],
                      if (badge != null) ...[
                        const SizedBox(width: 7),
                        GrassBagFresnelGlassSurface(
                          isPill: true,
                          innerWell: true,
                          tintColor: warnTone
                              ? t.warnSoft
                              : iconColor.withValues(alpha: t.isDark ? 0.22 : 0.13),
                          padding: const EdgeInsets.symmetric(horizontal: 7.5, vertical: 2),
                          child: Text(
                            badge!,
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w600,
                              color: warnTone ? t.warn : iconColor,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                  if (subtitle != null && subtitle!.isNotEmpty) ...[
                    const SizedBox(height: 2.5),
                    Text(
                      subtitle!,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: monoSubtitle ? 'monospace' : null,
                        fontSize: monoSubtitle ? 11.5 : 12,
                        height: 1.3,
                        color: t.text3,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (trailingExtra != null) ...[
              const SizedBox(width: 4),
              trailingExtra!,
            ],
            if (!tonalSelectionOnly) SizedBox(
              width: 27,
              height: 21,
              child: AnimatedSwitcher(
                duration: GrassBagMotion.duration(context, const Duration(milliseconds: 170)),
                switchInCurve: GrassBagMotion.nonOverlappingInCurve,
                switchOutCurve: GrassBagMotion.nonOverlappingOutCurve,
                transitionBuilder: (child, anim) => FadeTransition(
                  opacity: anim,
                  child: ScaleTransition(
                    scale: Tween<double>(begin: 0.72, end: 1.0).animate(anim),
                    child: child,
                  ),
                ),
                child: selected
                    ? Padding(
                        key: const ValueKey('opt-selected'),
                        padding: const EdgeInsets.only(left: 6),
                        child: Icon(
                          CupertinoIcons.checkmark_circle_fill,
                          size: 21,
                          color: accent,
                        ),
                      )
                    : const SizedBox.shrink(key: ValueKey('opt-idle')),
              ),
            ),
          ],
        ),
      ),
    ),
    );
    if (!tonalSelectionOnly) return row;
    // The detail button is a distinct focus target, not a second selection.
    return Semantics(
      container: true,
      button: true,
      selected: selected,
      child: FocusableActionDetector(
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) {
            onTap();
            return null;
          }),
        },
        child: Builder(
          builder: (context) => DecoratedBox(
            position: DecorationPosition.foreground,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(12),
              border: Focus.of(context).hasPrimaryFocus ? Border.all(color: accent, width: 2) : null,
            ),
            child: row,
          ),
        ),
      ),
    );
  }
}

class _LegendDot extends StatelessWidget {
  const _LegendDot({
    required this.color,
    required this.label,
    required this.value,
  });

  final Color color;
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return Row(
      children: [
        Container(
          width: 9,
          height: 9,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 7),
        Flexible(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 12, color: t.text2),
          ),
        ),
        const SizedBox(width: 4),
        Text(
          value,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
            fontFeatures: const [FontFeature.tabularFigures()],
            color: t.text3,
          ),
        ),
      ],
    );
  }
}

/// Leak-free shared Rename Session sheet (properly disposes `TextEditingController`).
void showRenameSessionSheet(
  BuildContext context,
  WidgetRef ref,
  ChatSessionItem session,
) {
  showGrassBagSheet<void>(
    context,
    title: '重命名对话',
    bodyBuilder: (ctx) => _RenameSessionSheetBody(session: session),
  );
}

class _RenameSessionSheetBody extends ConsumerStatefulWidget {
  const _RenameSessionSheetBody({required this.session});
  final ChatSessionItem session;

  @override
  ConsumerState<_RenameSessionSheetBody> createState() => _RenameSessionSheetBodyState();
}

class _RenameSessionSheetBodyState extends ConsumerState<_RenameSessionSheetBody> {
  late final TextEditingController _ctrl;
  String? _err;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: widget.session.title);
    if (_ctrl.text.isNotEmpty) {
      _ctrl.selection = TextSelection(baseOffset: 0, extentOffset: _ctrl.text.length);
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _save() {
    final clean = _ctrl.text.trim();
    if (clean.isEmpty) {
      setState(() => _err = '对话名称不能为空');
      return;
    }
    if (clean == widget.session.title.trim()) {
      Navigator.of(context).pop();
      return;
    }
    ref.read(appProvider.notifier).renameSession(widget.session.id, clean);
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final tier = ref.watch(appProvider.select((s) => s.glassTier));
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GrassBagTextField(
          controller: _ctrl,
          autofocus: true,
          placeholder: '输入对话名称…',
          insideGlass: true,
          hasError: _err != null,
          suffix: ValueListenableBuilder<TextEditingValue>(
            valueListenable: _ctrl,
            builder: (_, val, __) => val.text.isEmpty
                ? const SizedBox.shrink()
                : Semantics(
                    button: true,
                    label: '清空名称',
                    child: GrassBagSpringTap(
                      haptic: true,
                      pressedScale: 0.88,
                      enablePointerGlow: false,
                      onTap: () {
                        _ctrl.clear();
                        if (_err != null) setState(() => _err = null);
                      },
                      child: SizedBox(
                        width: 34,
                        height: 34,
                        child: Center(
                          child: Icon(CupertinoIcons.xmark_circle_fill, size: 16, color: t.text3),
                        ),
                      ),
                    ),
                  ),
          ),
          onChanged: (_) {
            if (_err != null) setState(() => _err = null);
          },
          onSubmitted: (_) => _save(),
        ),
        if (_err != null) ...[
          const SizedBox(height: 6),
          Text(_err!, style: TextStyle(fontSize: 12, color: t.err)),
        ],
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
                label: '保存',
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

/// Real Deliverable Preview Sheet — delegates to the unified flagship previewer
/// (syntax highlighting, Markdown/JSON/CSV modes, search, font zoom, pagination, and real file export).
void showDeliverablePreviewSheet(
  BuildContext context,
  WidgetRef ref, {
  required String name,
  String? path,
  String subtitle = '生成产物',
  String sizeLabel = '',
}) {
  showDeliverableFilePreviewSheet(
    context,
    name: name,
    path: path,
    subtitle: subtitle,
    sizeLabel: sizeLabel,
  );
}

/// Live Streaming Voice Dictation & Host Whisper Transcription Sheet.
void showVoiceInputSheet(
  BuildContext context,
  WidgetRef ref, {
  required ValueChanged<String> onTranscriptConfirmed,
  ValueChanged<String>? onSendDirectly,
  String? existingDraftPreview,
}) {
  final state = ref.read(appProvider);
  final hasNativeVoice = GrassBagNativeBridge.instance.hasNativeChannel;
  var hasUnsavedVoiceContent = false;
  showGrassBagSheet<void>(
    context,
    title: hasNativeVoice ? '语音听写' : '语音输入',
    onWillDismiss: () async {
      if (!hasUnsavedVoiceContent || !context.mounted) return true;
      return showGrassBagConfirmDialog(
        context,
        title: '放弃已听写的内容？',
        message: '未填入对话的文本将会丢失。',
        confirmLabel: '放弃',
        isDestructive: true,
      );
    },
    bodyBuilder: (ctx) => _VoiceInputSheetBody(
      tier: state.glassTier,
      speechConfigured: state.speechConfigured,
      existingDraftPreview: existingDraftPreview,
      onDirtyOrActiveChanged: (dirty) => hasUnsavedVoiceContent = dirty,
      onConfirm: (text) {
        hasUnsavedVoiceContent = false;
        Navigator.of(ctx).pop();
        onTranscriptConfirmed(text);
      },
      onSendDirectly: onSendDirectly == null
          ? null
          : (text) {
              hasUnsavedVoiceContent = false;
              Navigator.of(ctx).pop();
              onSendDirectly(text);
            },
    ),
  );
}

enum _VoiceDictationEngine { nativeStream, hostWhisper }

enum _VoiceLocaleMode { auto, zh, en }

class _VoiceInputSheetBody extends ConsumerStatefulWidget {
  const _VoiceInputSheetBody({
    required this.tier,
    required this.speechConfigured,
    required this.onConfirm,
    this.onSendDirectly,
    this.existingDraftPreview,
    this.onDirtyOrActiveChanged,
  });

  final GrassBagGlassTier tier;
  final bool speechConfigured;
  final ValueChanged<String> onConfirm;
  final ValueChanged<String>? onSendDirectly;
  final String? existingDraftPreview;
  final ValueChanged<bool>? onDirtyOrActiveChanged;

  @override
  ConsumerState<_VoiceInputSheetBody> createState() => _VoiceInputSheetBodyState();
}

class _VoiceInputSheetBodyState extends ConsumerState<_VoiceInputSheetBody> {
  static const int _kWaveBars = 24;

  final _ctrl = TextEditingController();
  final ValueNotifier<List<double>> _waveBars =
      ValueNotifier<List<double>>(List<double>.filled(_kWaveBars, 0.08));
  StreamSubscription<NativeEvent>? _nativeSub;
  Timer? _elapsedTimer;
  Timer? _autoRestartSpeechTimer;

  _VoiceDictationEngine _engine = _VoiceDictationEngine.nativeStream;
  _VoiceLocaleMode _localeMode = _VoiceLocaleMode.auto;
  bool _nativeRecognizerAvailable = false;
  bool _checkingEngine = false;
  bool _isRecording = false;
  bool _userRequestedRecording = false;
  bool _isTranscribingHost = false;
  int _elapsedSec = 0;
  bool _hasText = false;
  String _committedPrefix = '';
  String _committedSuffix = '';
  String? _errorText;

  bool get _hasNativeVoice => GrassBagNativeBridge.instance.hasNativeChannel;

  String get _nativeSpeechLocale => switch (_localeMode) {
        _VoiceLocaleMode.auto => GrassBagNativeBridge.instance.isAndroidNative ? 'auto' : '',
        _VoiceLocaleMode.zh => 'zh-CN',
        _VoiceLocaleMode.en => 'en-US',
      };

  String get _whisperLanguageCode => switch (_localeMode) {
        _VoiceLocaleMode.auto => '',
        _VoiceLocaleMode.zh => 'zh',
        _VoiceLocaleMode.en => 'en',
      };

  void _snapshotCursorAffixes() {
    final text = _ctrl.text;
    final sel = _ctrl.selection;
    final start = sel.isValid ? sel.start.clamp(0, text.length) : text.length;
    final end = sel.isValid ? sel.end.clamp(start, text.length) : text.length;
    _committedPrefix = text.substring(0, start);
    _committedSuffix = text.substring(end);
  }

  void _scheduleSeamlessNativeRestart({int delayMs = 90}) {
    _autoRestartSpeechTimer?.cancel();
    if (!_userRequestedRecording || !mounted || _engine != _VoiceDictationEngine.nativeStream) {
      return;
    }
    _autoRestartSpeechTimer = Timer(Duration(milliseconds: delayMs), () async {
      if (!mounted ||
          !_userRequestedRecording ||
          _engine != _VoiceDictationEngine.nativeStream) {
        return;
      }
      final res = await GrassBagNativeBridge.instance.startSpeechListening(
        locale: _nativeSpeechLocale,
      );
      if (!mounted) return;
      if (!res.ok && _userRequestedRecording) {
        _userRequestedRecording = false;
        _stopElapsedTimer();
        setState(() {
          _isRecording = false;
          _errorText = res.error ?? '连续听写中断，请点击麦克风继续';
        });
      }
    });
  }

  @override
  void initState() {
    super.initState();
    _ctrl.addListener(_onTextChanged);
    if (_hasNativeVoice) {
      _nativeSub = GrassBagNativeBridge.instance.events.listen(_onNativeEvent);
      unawaited(_probeAndAutoStartAndroidVoice());
    }
  }

  Future<void> _probeAndAutoStartAndroidVoice() async {
    setState(() => _checkingEngine = true);
    final nativeOk = await GrassBagNativeBridge.instance.isNativeSpeechAvailable();
    if (!mounted) return;
    setState(() {
      _nativeRecognizerAvailable = nativeOk;
      _engine = nativeOk
          ? _VoiceDictationEngine.nativeStream
          : (widget.speechConfigured
              ? _VoiceDictationEngine.hostWhisper
              : _VoiceDictationEngine.nativeStream);
      _checkingEngine = false;
    });
    if (nativeOk || widget.speechConfigured) {
      await _startCapture();
    }
  }

  void _onNativeEvent(NativeEvent ev) {
    if (!mounted) return;
    final type = ev.type;
    final data = ev.data;
    if (type == 'speech.rms') {
      final rawRms = ((data['rms'] ?? data['rmsDb']) as num?)?.toDouble() ?? 0.0;
      // Normalize Android SpeechRecognizer/AudioRecord dB (-2..12) into 0.08..1.0
      final level = ((rawRms + 2.0) / 12.0).clamp(0.08, 1.0);
      final prev = _waveBars.value;
      final next = <double>[...prev.skip(1), level];
      _waveBars.value = next;
      return;
    }
    if (type == 'speech.partial' || type == 'speech.final') {
      final segment = (data['text'] ?? '').toString().trim();
      if (segment.isEmpty) {
        if (type == 'speech.final' &&
            _engine == _VoiceDictationEngine.nativeStream &&
            _userRequestedRecording) {
          _scheduleSeamlessNativeRestart();
        }
        return;
      }
      final prefix = _committedPrefix;
      final suffix = _committedSuffix;
      final leadSep = (prefix.isNotEmpty &&
              !prefix.endsWith(' ') &&
              !prefix.endsWith('\n') &&
              RegExp(r'[a-zA-Z0-9]$').hasMatch(prefix) &&
              RegExp(r'^[a-zA-Z0-9]').hasMatch(segment))
          ? ' '
          : '';
      final trailSep = (suffix.isNotEmpty &&
              !suffix.startsWith(' ') &&
              !suffix.startsWith('\n') &&
              RegExp(r'[a-zA-Z0-9]$').hasMatch(segment) &&
              RegExp(r'^[a-zA-Z0-9]').hasMatch(suffix))
          ? ' '
          : '';
      final nextPrefix = '$prefix$leadSep$segment';
      final combined = '$nextPrefix$trailSep$suffix';
      _ctrl.value = TextEditingValue(
        text: combined,
        selection: TextSelection.collapsed(offset: nextPrefix.length),
      );
      if (type == 'speech.final') {
        _committedPrefix = nextPrefix;
        if (_engine == _VoiceDictationEngine.nativeStream && _userRequestedRecording) {
          _scheduleSeamlessNativeRestart();
        } else {
          setState(() => _isRecording = false);
          _stopElapsedTimer();
        }
      }
      return;
    }
    if (type == 'speech.state') {
      final st = (data['state'] ?? '').toString();
      if (st == 'max_duration_reached' &&
          _engine == _VoiceDictationEngine.hostWhisper &&
          _isRecording) {
        unawaited(_stopCapture());
        return;
      }
      if (st == 'stopped' || st == 'idle' || st == 'done') {
        if (_engine == _VoiceDictationEngine.nativeStream &&
            _isRecording &&
            !_userRequestedRecording) {
          setState(() => _isRecording = false);
          _stopElapsedTimer();
        }
      }
      return;
    }
    if (type == 'speech.error') {
      final code = (data['code'] as num?)?.toInt();
      // SpeechRecognizer fires ERROR_SPEECH_TIMEOUT (6) / ERROR_NO_MATCH (7) on natural thinking pauses;
      // keep continuous dictation alive without flashing an error banner!
      if (_engine == _VoiceDictationEngine.nativeStream &&
          _userRequestedRecording &&
          (code == 6 || code == 7)) {
        _scheduleSeamlessNativeRestart(delayMs: 120);
        return;
      }
      final msg = (data['message'] ?? '语音识别暂时不可用').toString();
      _userRequestedRecording = false;
      _autoRestartSpeechTimer?.cancel();
      _stopElapsedTimer();
      setState(() {
        _isRecording = false;
        _errorText = msg;
      });
    }
  }

  void _startElapsedTimer() {
    _elapsedTimer?.cancel();
    _elapsedSec = 0;
    _elapsedTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _isRecording) {
        setState(() => _elapsedSec++);
      }
    });
  }

  void _stopElapsedTimer() {
    _elapsedTimer?.cancel();
    _elapsedTimer = null;
  }

  Future<bool> _ensureMicPermission() async {
    final res = await GrassBagNativeBridge.instance.requestRuntimePermission('microphone');
    final granted = res['granted'] == true || (res['status'] ?? '') == 'granted';
    if (!granted && mounted) {
      setState(() => _errorText = '未授予麦克风权限，请在系统设置中开启');
    }
    return granted;
  }

  Future<void> _startCapture() async {
    if (_isRecording || _isTranscribingHost || !_hasNativeVoice) return;
    setState(() => _errorText = null);
    final granted = await _ensureMicPermission();
    if (!mounted || !granted) return;

    _autoRestartSpeechTimer?.cancel();
    _snapshotCursorAffixes();
    _waveBars.value = List<double>.filled(_kWaveBars, 0.10);

    if (_engine == _VoiceDictationEngine.nativeStream) {
      if (!_nativeRecognizerAvailable) {
        setState(() {
          _errorText = widget.speechConfigured
              ? '系统语音服务不可用，请切换主机转写或使用键盘麦克风'
              : '系统语音服务不可用，请使用键盘麦克风';
        });
        return;
      }
      final res = await GrassBagNativeBridge.instance.startSpeechListening(
        locale: _nativeSpeechLocale,
      );
      if (!mounted) return;
      if (res.ok) {
        GrassBagHaptics.confirm();
        _userRequestedRecording = true;
        setState(() => _isRecording = true);
        _startElapsedTimer();
      } else {
        _userRequestedRecording = false;
        setState(() => _errorText = res.error ?? '启动系统实时语音听写失败，请重试或改用键盘语音输入');
      }
    } else {
      final res = await GrassBagNativeBridge.instance.startWavRecording();
      if (!mounted) return;
      if (res.ok) {
        GrassBagHaptics.confirm();
        _userRequestedRecording = true;
        setState(() => _isRecording = true);
        _startElapsedTimer();
      } else {
        _userRequestedRecording = false;
        setState(() => _errorText = res.error ?? '启动麦克风录音失败，请检查麦克风是否被其他应用占用');
      }
    }
  }

  Future<void> _stopCapture() async {
    if (!_isRecording) return;
    _userRequestedRecording = false;
    _autoRestartSpeechTimer?.cancel();
    _stopElapsedTimer();
    GrassBagHaptics.selection();
    if (_engine == _VoiceDictationEngine.nativeStream) {
      setState(() => _isRecording = false);
      await GrassBagNativeBridge.instance.stopSpeechListening();
    } else {
      setState(() {
        _isRecording = false;
        _isTranscribingHost = true;
      });
      final wav = await GrassBagNativeBridge.instance.stopWavRecording();
      if (!mounted) return;
      if (wav == null || wav.isEmpty) {
        setState(() {
          _isTranscribingHost = false;
          _errorText = '未采集到有效语音片段，请靠近麦克风重试';
        });
        return;
      }
      final transcript = await ref
          .read(appProvider.notifier)
          .transcribeRecordedWav(wav, language: _whisperLanguageCode);
      if (!mounted) return;
      setState(() => _isTranscribingHost = false);
      if (transcript != null && transcript.trim().isNotEmpty) {
        final clean = transcript.trim();
        _snapshotCursorAffixes();
        final leadSep = (_committedPrefix.isNotEmpty &&
                !_committedPrefix.endsWith(' ') &&
                !_committedPrefix.endsWith('\n'))
            ? ' '
            : '';
        final trailSep = (_committedSuffix.isNotEmpty &&
                !_committedSuffix.startsWith(' ') &&
                !_committedSuffix.startsWith('\n'))
            ? ' '
            : '';
        final nextPrefix = '$_committedPrefix$leadSep$clean';
        final combined = '$nextPrefix$trailSep$_committedSuffix';
        _ctrl.value = TextEditingValue(
          text: combined,
          selection: TextSelection.collapsed(offset: nextPrefix.length),
        );
        _committedPrefix = nextPrefix;
      } else {
        setState(() => _errorText = '主机语音转写未返回文字，请检查语音模型配置或重试');
      }
    }
  }

  Future<void> _switchLocaleMode(_VoiceLocaleMode next) async {
    if (_localeMode == next || _isTranscribingHost) return;
    GrassBagHaptics.selection();
    setState(() {
      _localeMode = next;
      _errorText = null;
    });
    if (_isRecording && _engine == _VoiceDictationEngine.nativeStream) {
      _autoRestartSpeechTimer?.cancel();
      _snapshotCursorAffixes();
      await GrassBagNativeBridge.instance.cancelSpeechListening();
      if (!mounted || !_userRequestedRecording) return;
      _scheduleSeamlessNativeRestart(delayMs: 80);
    }
  }

  Future<void> _switchEngine(_VoiceDictationEngine next) async {
    if (_engine == next || _isTranscribingHost) return;
    _userRequestedRecording = false;
    _autoRestartSpeechTimer?.cancel();
    if (_isRecording) {
      _stopElapsedTimer();
      setState(() => _isRecording = false);
      if (_engine == _VoiceDictationEngine.nativeStream) {
        await GrassBagNativeBridge.instance.cancelSpeechListening();
      } else {
        await GrassBagNativeBridge.instance.stopWavRecording();
      }
    }
    if (!mounted) return;
    GrassBagHaptics.selection();
    setState(() {
      _engine = next;
      _errorText = null;
    });
  }

  void _onTextChanged() {
    final next = _ctrl.text.trim().isNotEmpty;
    if (next != _hasText) {
      setState(() => _hasText = next);
      widget.onDirtyOrActiveChanged?.call(next || _isTranscribingHost);
    }
  }

  @override
  void dispose() {
    _userRequestedRecording = false;
    _autoRestartSpeechTimer?.cancel();
    _stopElapsedTimer();
    _nativeSub?.cancel();
    if (_isRecording) {
      if (_engine == _VoiceDictationEngine.nativeStream) {
        unawaited(GrassBagNativeBridge.instance.cancelSpeechListening());
      } else {
        unawaited(GrassBagNativeBridge.instance.stopWavRecording());
      }
    }
    _waveBars.dispose();
    _ctrl.removeListener(_onTextChanged);
    _ctrl.dispose();
    super.dispose();
  }

  String _formatElapsed(int sec) {
    final m = (sec ~/ 60).toString().padLeft(2, '0');
    final s = (sec % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final showEngineToggle = _hasNativeVoice && widget.speechConfigured;
    final canRecordAndroid = _hasNativeVoice && (_nativeRecognizerAvailable || widget.speechConfigured);

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (showEngineToggle) ...[
          GrassBagSegmentedControl(
            labels: const ['系统流式听写', '主机高精转写'],
            selectedIndex: _engine == _VoiceDictationEngine.hostWhisper ? 1 : 0,
            tier: widget.tier,
            height: 36,
            onSelected: (idx) {
              if (_isTranscribingHost) return;
              unawaited(
                _switchEngine(
                  idx == 1
                      ? _VoiceDictationEngine.hostWhisper
                      : _VoiceDictationEngine.nativeStream,
                ),
              );
            },
          ),
          const SizedBox(height: 10),
        ],
        if (canRecordAndroid) ...[
          Row(
            children: [
              Text(
                '识别语言',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: t.text3,
                ),
              ),
              const SizedBox(width: 8),
              for (final opt in const [
                (_VoiceLocaleMode.auto, '自动'),
                (_VoiceLocaleMode.zh, '中文'),
                (_VoiceLocaleMode.en, 'English'),
              ]) ...[
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: GrassBagSpringTap(
                    haptic: true,
                    enabled: !_isTranscribingHost,
                    onTap: () => unawaited(_switchLocaleMode(opt.$1)),
                    child: GrassBagFresnelGlassSurface(
                      isPill: true,
                      innerWell: true,
                      tintColor: _localeMode == opt.$1 ? t.primarySoft : t.fill1,
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4.5),
                      child: Text(
                        opt.$2,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: _localeMode == opt.$1 ? t.primary : t.text2,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 10),
          GrassBagFresnelGlassSurface(
            borderRadius: 16,
            innerWell: true,
            tintColor: _isRecording ? t.primarySoft : t.fill1,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(
              children: [
                GrassBagSpringTap(
                  haptic: true,
                  enabled: !_isTranscribingHost,
                  onTap: () {
                    if (_isTranscribingHost) return;
                    unawaited(_isRecording ? _stopCapture() : _startCapture());
                  },
                  child: Container(
                    width: 38,
                    height: 38,
                    decoration: ShapeDecoration(
                      color: _isRecording ? t.err : t.primary,
                      shape: CircleBorder(
                        side: BorderSide(
                          color: Colors.white.withValues(alpha: t.isDark ? 0.18 : 0.28),
                          width: 0.55,
                        ),
                      ),
                    ),
                    child: Center(
                      child: _isTranscribingHost || _checkingEngine
                          ? GrassBagActivityIndicator(radius: 8, color: t.onPrimary)
                          : Icon(
                              _isRecording ? CupertinoIcons.stop_fill : CupertinoIcons.mic_fill,
                              size: 17,
                              color: _isRecording ? Colors.white : t.onPrimary,
                            ),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              _isTranscribingHost
                                  ? '正在转写…'
                                  : (_isRecording
                                      ? (_engine == _VoiceDictationEngine.nativeStream
                                          ? '正在听写… 点停止结束'
                                          : '正在录音（最长 90s）… 点停止转写')
                                      : '点按麦克风继续'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                                color: _isRecording ? t.primary : t.text2,
                              ),
                            ),
                          ),
                          if (_isRecording)
                            Text(
                              _formatElapsed(_elapsedSec),
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                fontFeatures: const [FontFeature.tabularFigures()],
                                color: t.err,
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      SizedBox(
                        height: 22,
                        child: RepaintBoundary(
                          child: ValueListenableBuilder<List<double>>(
                            valueListenable: _waveBars,
                            builder: (_, bars, __) => CustomPaint(
                              painter: _VoiceWaveformPainter(
                                bars: bars,
                                activeColor: _isRecording ? t.primary : t.text3.withValues(alpha: 0.45),
                              ),
                              size: const Size(double.infinity, 22),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
        ] else ...[
          GrassBagStatusBanner(
            tone: widget.speechConfigured ? GrassBagBannerTone.ok : GrassBagBannerTone.info,
            icon: CupertinoIcons.mic_fill,
            message: _hasNativeVoice
                ? (_errorText ?? '系统语音引擎不可用，请用输入法麦克风听写。')
                : '点按下方输入框，用系统听写（Fn×2 / Win+H）或输入法麦克风输入。',
          ),
          const SizedBox(height: 12),
        ],
        if (_errorText != null && canRecordAndroid) ...[
          GrassBagStatusBanner(
            tone: GrassBagBannerTone.warn,
            icon: CupertinoIcons.exclamationmark_triangle_fill,
            message: _errorText!,
          ),
          const SizedBox(height: 10),
        ],
        if (widget.existingDraftPreview != null &&
            widget.existingDraftPreview!.trim().isNotEmpty) ...[
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              children: [
                Icon(CupertinoIcons.text_cursor, size: 12.5, color: t.primary),
                const SizedBox(width: 5),
                Expanded(
                  child: Text(
                    '确认后将插入到当前草稿光标位置',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w500,
                      color: t.text3,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
        GrassBagTextField(
          controller: _ctrl,
          autofocus: !canRecordAndroid,
          maxLines: 5,
          minLines: 3,
          textInputAction: TextInputAction.newline,
          placeholder: canRecordAndroid
              ? '识别文字将显示在这里，可随时编辑…'
              : '使用语音听写或直接输入…',
          padding: const EdgeInsets.all(12),
          insideGlass: true,
        ),
        const SizedBox(height: 14),
        if (widget.onSendDirectly != null)
          Row(
            children: [
              Expanded(
                child: GrassBagSecondaryGlassButton(
                  label: '填入输入框',
                  icon: CupertinoIcons.text_cursor,
                  height: 44,
                  tier: widget.tier,
                  insideGlass: true,
                  enabled: _hasText && !_isTranscribingHost,
                  onTap: (_hasText && !_isTranscribingHost)
                      ? () {
                          if (_isRecording) unawaited(_stopCapture());
                          widget.onConfirm(_ctrl.text.trim());
                        }
                      : null,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: GrassBagPrimaryGlassButton(
                  label: '直接发送',
                  icon: CupertinoIcons.arrow_up_circle_fill,
                  height: 44,
                  tier: widget.tier,
                  insideGlass: true,
                  enabled: _hasText && !_isTranscribingHost,
                  onTap: (_hasText && !_isTranscribingHost)
                      ? () {
                          if (_isRecording) unawaited(_stopCapture());
                          widget.onSendDirectly!(_ctrl.text.trim());
                        }
                      : null,
                ),
              ),
            ],
          )
        else
          GrassBagPrimaryGlassButton(
            label: '确认填入输入框',
            icon: CupertinoIcons.checkmark_alt,
            tier: widget.tier,
            insideGlass: true,
            enabled: _hasText && !_isTranscribingHost,
            onTap: (_hasText && !_isTranscribingHost)
                ? () => widget.onConfirm(_ctrl.text.trim())
                : null,
          ),
      ],
    );
  }
}

class _VoiceWaveformPainter extends CustomPainter {
  const _VoiceWaveformPainter({
    required this.bars,
    required this.activeColor,
  });

  final List<double> bars;
  final Color activeColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (bars.isEmpty || size.width <= 0 || size.height <= 0) return;
    final paint = Paint()
      ..color = activeColor
      ..style = PaintingStyle.fill;
    final count = bars.length;
    const gap = 3.0;
    final barW = ((size.width - gap * (count - 1)) / count).clamp(2.0, 8.0);
    final totalW = barW * count + gap * (count - 1);
    var x = ((size.width - totalW) * 0.5).clamp(0.0, size.width);
    final midY = size.height * 0.5;
    for (var i = 0; i < count; i++) {
      final h = (bars[i].clamp(0.08, 1.0) * size.height).clamp(3.0, size.height);
      final rect = RRect.fromRectAndRadius(
        Rect.fromCenter(center: Offset(x + barW * 0.5, midY), width: barW, height: h),
        Radius.circular(barW * 0.5),
      );
      canvas.drawRRect(rect, paint);
      x += barW + gap;
    }
  }

  @override
  bool shouldRepaint(covariant _VoiceWaveformPainter oldDelegate) =>
      oldDelegate.bars != bars || oldDelegate.activeColor != activeColor;
}

/// Single image entry displayed inside [showImagePreviewDialog]'s swipeable lightbox gallery.
class GrassBagImagePreviewItem {
  const GrassBagImagePreviewItem({
    this.bytes,
    this.url,
    this.title,
    this.mimeType,
    this.heroTag,
  });

  final Uint8List? bytes;
  final String? url;
  final String? title;
  final String? mimeType;
  final Object? heroTag;

  bool get isValid =>
      (bytes != null && bytes!.isNotEmpty) || (url != null && url!.trim().isNotEmpty);
}

/// Studio backdrop surface modes for image previews (shared by inline file preview & fullscreen lightbox).
enum GrassBagImagePreviewSurface {
  /// Deep cinema darkroom (`#080B11`) — ideal for photos, screenshots & light-ink transparent PNGs.
  dark,

  /// Soft paper studio (`#F4F6FA`) — ideal for black-ink diagrams, charts & dark-line transparent PNGs.
  light,

  /// Subtle dark alpha checkerboard (`#151A23` / `#1F2633`) — shows alpha boundaries without white glare.
  darkGrid,

  /// Crisp light alpha checkerboard (`#EDF0F6` / `#DCE2EC`) — classic Preview/Figma transparency grid.
  lightGrid;

  bool get isLight =>
      this == GrassBagImagePreviewSurface.light ||
      this == GrassBagImagePreviewSurface.lightGrid;

  String get shortLabel => switch (this) {
        GrassBagImagePreviewSurface.dark => '深色',
        GrassBagImagePreviewSurface.light => '浅色',
        GrassBagImagePreviewSurface.darkGrid => '暗格',
        GrassBagImagePreviewSurface.lightGrid => '亮格',
      };
}

GrassBagImagePreviewSurface? _rememberedImagePreviewSurface;

@visibleForTesting
void debugResetRememberedImagePreviewSurface() {
  _rememberedImagePreviewSurface = null;
}

/// Fullscreen pinch-zoom & swipe-gallery image lightbox preview for composer attachments,
/// sent photos, file previews, and Markdown images. Uses a translucent `PageRouteBuilder`
/// so [Hero] flights from thumbnails work natively!
void showImagePreviewDialog(
  BuildContext context, {
  Uint8List? bytes,
  String? url,
  String? title,
  String? mimeType,
  Object? heroTag,
  List<GrassBagImagePreviewItem>? items,
  int initialIndex = 0,
  GrassBagImagePreviewSurface? initialSurface,
  ChatSessionScope? temporaryOwner,
}) {
  if (!context.mounted) return;
  // A private lightbox uses its own renderer on every platform, including
  // untagged openings from inline Markdown. An explicit retired owner never
  // falls back to the ordinary exportable route.
  final owner = currentTemporaryPreviewOwner(context);
  if (temporaryOwner != null && owner != temporaryOwner) return;
  final effectiveItems = <GrassBagImagePreviewItem>[
    if (items != null && items.isNotEmpty)
      ...items.where((e) => e.isValid)
    else if ((bytes != null && bytes.isNotEmpty) || (url != null && url.trim().isNotEmpty))
      GrassBagImagePreviewItem(
        bytes: bytes,
        url: url?.trim(),
        title: title,
        mimeType: mimeType,
        heroTag: heroTag,
      ),
  ];
  if (effectiveItems.isEmpty) return;
  final clampedIndex = initialIndex.clamp(0, effectiveItems.length - 1);
  if (owner != null) {
    showTemporaryImageGallery(
      context,
      owner: owner,
      images: [
        for (final item in effectiveItems)
          (name: item.title ?? '图片预览', bytes: item.bytes),
      ],
      initialIndex: clampedIndex,
    );
    return;
  }
  final hasHero = effectiveItems[clampedIndex].heroTag != null;
  final reduceMotion = MediaQuery.disableAnimationsOf(context);
  final transDur = reduceMotion
      ? const Duration(milliseconds: 90)
      : Duration(milliseconds: hasHero ? 260 : 220);

  _grassBagOpenSheetDepth.value++;
  Navigator.of(context, rootNavigator: true)
      .push<void>(
    PageRouteBuilder<void>(
      opaque: false,
      barrierDismissible: false,
      barrierColor: Colors.transparent,
      transitionDuration: transDur,
      reverseTransitionDuration: reduceMotion
          ? const Duration(milliseconds: 80)
          : const Duration(milliseconds: 200),
      pageBuilder: (ctx, _, __) => _GrassBagImageLightbox(
        items: effectiveItems,
        initialIndex: clampedIndex,
        initialSurface: initialSurface,
      ),
      transitionsBuilder: (ctx, anim, _, child) => _ImageLightboxRouteTransition(
        animation: anim,
        hasHero: hasHero,
        child: child,
      ),
    ),
  )
      .whenComplete(() {
    final nextDepth = _grassBagOpenSheetDepth.value - 1;
    _grassBagOpenSheetDepth.value = nextDepth < 0 ? 0 : nextDepth;
  });
}

class _ImageLightboxRouteTransition extends StatefulWidget {
  const _ImageLightboxRouteTransition({
    required this.animation,
    required this.hasHero,
    required this.child,
  });

  final Animation<double> animation;
  final bool hasHero;
  final Widget child;

  @override
  State<_ImageLightboxRouteTransition> createState() =>
      _ImageLightboxRouteTransitionState();
}

class _ImageLightboxRouteTransitionState
    extends State<_ImageLightboxRouteTransition> {
  late CurvedAnimation _curve;
  late Animation<double> _scale;

  void _init() {
    _curve = CurvedAnimation(
      parent: widget.animation,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    );
    _scale = Tween<double>(begin: 0.94, end: 1.0).animate(_curve);
  }

  @override
  void initState() {
    super.initState();
    _init();
  }

  @override
  void didUpdateWidget(covariant _ImageLightboxRouteTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.animation != widget.animation) {
      _curve.dispose();
      _init();
    }
  }

  @override
  void dispose() {
    _curve.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    if (reduceMotion || widget.hasHero) {
      return FadeTransition(
        opacity: _curve,
        child: widget.child,
      );
    }
    return FadeTransition(
      opacity: _curve,
      child: ScaleTransition(
        scale: _scale,
        child: widget.child,
      ),
    );
  }
}

class _CheckerboardBackdropPainter extends CustomPainter {
  const _CheckerboardBackdropPainter({required this.isDark});

  final bool isDark;

  static const double _squareSize = 14.0;

  @override
  void paint(Canvas canvas, Size size) {
    final baseColor = isDark ? const Color(0xFF151A23) : const Color(0xFFEDF0F6);
    final altColor = isDark ? const Color(0xFF1F2633) : const Color(0xFFDCE2EC);
    final basePaint = Paint()..color = baseColor;
    final altPaint = Paint()..color = altColor;
    canvas.drawRect(Offset.zero & size, basePaint);
    final cols = (size.width / _squareSize).ceil();
    final rows = (size.height / _squareSize).ceil();
    for (var r = 0; r < rows; r++) {
      for (var c = (r.isEven ? 0 : 1); c < cols; c += 2) {
        canvas.drawRect(
          Rect.fromLTWH(c * _squareSize, r * _squareSize, _squareSize, _squareSize),
          altPaint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _CheckerboardBackdropPainter old) => old.isDark != isDark;
}

class _GrassBagImageLightbox extends StatefulWidget {
  const _GrassBagImageLightbox({
    required this.items,
    required this.initialIndex,
    this.initialSurface,
  });

  final List<GrassBagImagePreviewItem> items;
  final int initialIndex;
  final GrassBagImagePreviewSurface? initialSurface;

  @override
  State<_GrassBagImageLightbox> createState() => _GrassBagImageLightboxState();
}

class _GrassBagImageLightboxState extends State<_GrassBagImageLightbox>
    with TickerProviderStateMixin {
  late final PageController _pageCtrl;
  late final SingleSpringController _dragSpring;
  late final SingleSpringController _dragXSpring;
  late final AnimationController _hudCtrl;
  final ValueNotifier<double> _scaleNotifier = ValueNotifier<double>(1.0);
  final ValueNotifier<int> _pointerCountNotifier = ValueNotifier<int>(0);
  final Set<int> _activePointerIds = <int>{};
  final FocusNode _focusNode = FocusNode();
  final Map<int, GlobalKey<_LightboxPhotoPageState>> _pageKeys = {};
  final Map<int, Size> _dimsByIndex = {};

  late int _currentIndex;
  bool _showHud = true;
  bool _crossedDragDismiss = false;
  late GrassBagImagePreviewSurface _surface;
  bool _busyAction = false;
  bool _savedFlash = false;
  bool _copiedUrl = false;
  Timer? _flashTimer;

  GrassBagImagePreviewItem get _activeItem => widget.items[_currentIndex];
  bool get _isZoomed => _scaleNotifier.value > 1.03;

  @override
  void initState() {
    super.initState();
    _currentIndex = widget.initialIndex;
    _surface = widget.initialSurface ??
        _rememberedImagePreviewSurface ??
        GrassBagImagePreviewSurface.dark;
    _pageCtrl = PageController(initialPage: widget.initialIndex);
    _dragSpring = SingleSpringController(
      vsync: this,
      spring: GlassSpring.snappy(duration: const Duration(milliseconds: 260)),
      initialValue: 0.0,
    )..addListener(_syncHudFromDrag);
    _dragXSpring = SingleSpringController(
      vsync: this,
      spring: GlassSpring.snappy(duration: const Duration(milliseconds: 260)),
      initialValue: 0.0,
    );
    _hudCtrl = AnimationController(
      vsync: this,
      value: 1.0,
      duration: const Duration(milliseconds: 190),
    );
  }

  void _syncHudFromDrag() {
    final shouldShow = _showHud && _dragSpring.value.abs() < 16.0;
    final target = shouldShow ? 1.0 : 0.0;
    if ((_hudCtrl.value - target).abs() < 0.01 && !_hudCtrl.isAnimating) return;
    if (mounted && GrassBagMotion.reduceMotion(context)) {
      _hudCtrl.value = target;
    } else if (shouldShow) {
      _hudCtrl.forward();
    } else {
      _hudCtrl.reverse();
    }
  }

  void _toggleHudVisibility() {
    setState(() => _showHud = !_showHud);
    _syncHudFromDrag();
  }

  @override
  void dispose() {
    _flashTimer?.cancel();
    _dragSpring.removeListener(_syncHudFromDrag);
    _dragSpring.dispose();
    _dragXSpring.dispose();
    _hudCtrl.dispose();
    _scaleNotifier.dispose();
    _pointerCountNotifier.dispose();
    _pageCtrl.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  GlobalKey<_LightboxPhotoPageState> _keyFor(int index) =>
      _pageKeys.putIfAbsent(index, () => GlobalKey<_LightboxPhotoPageState>());

  void _selectSurface(GrassBagImagePreviewSurface next) {
    if (_surface == next) return;
    GrassBagHaptics.selection();
    _rememberedImagePreviewSurface = next;
    setState(() => _surface = next);
  }

  void _showToast(String msg, {ToastTone tone = ToastTone.ok}) {
    if (!mounted) return;
    try {
      ProviderScope.containerOf(context, listen: false)
          .read(appProvider.notifier)
          .showToast(msg, tone: tone);
    } catch (_) {}
  }

  String _resolvedFilename(GrassBagImagePreviewItem item) {
    final rawTitle = (item.title ?? '').trim();
    if (rawTitle.isNotEmpty && rawTitle != '图片预览' && !rawTitle.startsWith('http')) {
      final base = rawTitle.split(RegExp(r'[/\\]')).where((s) => s.isNotEmpty).lastOrNull ?? rawTitle;
      if (base.contains('.')) return base;
      return '$base.${_extForMime(item.mimeType)}';
    }
    final url = item.url;
    if (url != null && url.isNotEmpty) {
      final uri = Uri.tryParse(url);
      final seg = uri?.pathSegments.where((s) => s.isNotEmpty).lastOrNull;
      if (seg != null && seg.contains('.') && seg.length <= 80) return seg;
    }
    return 'grassbag-image-${DateTime.now().millisecondsSinceEpoch}.${_extForMime(item.mimeType)}';
  }

  String _extForMime(String? mime) {
    final m = (mime ?? '').toLowerCase();
    if (m.contains('jpeg') || m.contains('jpg')) return 'jpg';
    if (m.contains('webp')) return 'webp';
    if (m.contains('gif')) return 'gif';
    return 'png';
  }

  String _resolvedMime(GrassBagImagePreviewItem item, String filename) {
    if (item.mimeType != null && item.mimeType!.isNotEmpty) return item.mimeType!;
    final lower = filename.toLowerCase();
    if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) return 'image/jpeg';
    if (lower.endsWith('.webp')) return 'image/webp';
    if (lower.endsWith('.gif')) return 'image/gif';
    return 'image/png';
  }

  Future<Uint8List?> _resolveActiveBytes() async {
    final item = _activeItem;
    if (item.bytes != null && item.bytes!.isNotEmpty) return item.bytes;
    final url = item.url;
    if (url != null && url.isNotEmpty) {
      return fetchRemoteBytes(url);
    }
    return null;
  }

  Future<void> _saveImage() async {
    if (_busyAction) return;
    setState(() => _busyAction = true);
    try {
      final item = _activeItem;
      final filename = _resolvedFilename(item);
      final mime = _resolvedMime(item, filename);
      final data = await _resolveActiveBytes();
      if (!mounted) return;
      if (data == null || data.isEmpty) {
        if (item.url != null && item.url!.isNotEmpty) {
          final opened = openUrlInNewTab(item.url!) ||
              await GrassBagNativeBridge.instance.openExternalUrl(item.url!);
          _showToast(
            opened ? '已在浏览器打开原图，可长按保存' : '未能获取原图数据',
            tone: opened ? ToastTone.info : ToastTone.warn,
          );
        } else {
          _showToast('图片数据为空，无法保存', tone: ToastTone.warn);
        }
        return;
      }
      if (GrassBagNativeBridge.instance.hasNativeChannel) {
        final res = await GrassBagNativeBridge.instance.saveImageBytes(
          bytes: data,
          filename: filename,
          mimeType: mime,
        );
        if (!mounted) return;
        if (res.ok) {
          _triggerSavedFlash();
          _showToast(
            GrassBagAppleNativeUi.isMacOs
                ? '已保存图片 · ${res.location ?? filename}'
                : '已保存至相册 · ${res.location ?? filename}',
          );
        } else if (res.error != 'cancelled') {
          _showToast(res.error ?? '保存失败', tone: ToastTone.error);
        }
        return;
      }
      final saved = downloadWebBytes(filename, data, mimeType: mime);
      if (saved) {
        _triggerSavedFlash();
        _showToast(kIsWeb ? '已开始下载 $filename' : '已保存至下载目录 · $filename');
      } else {
        _showToast('当前环境暂不支持直接保存', tone: ToastTone.warn);
      }
    } finally {
      if (mounted) setState(() => _busyAction = false);
    }
  }

  void _triggerSavedFlash() {
    _flashTimer?.cancel();
    setState(() => _savedFlash = true);
    _flashTimer = Timer(const Duration(milliseconds: 1800), () {
      if (mounted) setState(() => _savedFlash = false);
    });
  }

  Future<void> _shareImage() async {
    if (_busyAction) return;
    setState(() => _busyAction = true);
    try {
      final item = _activeItem;
      final filename = _resolvedFilename(item);
      final mime = _resolvedMime(item, filename);
      final data = await _resolveActiveBytes();
      if (!mounted) return;
      if (data != null && data.isNotEmpty) {
        if (GrassBagNativeBridge.instance.hasNativeChannel) {
          final ok = await GrassBagNativeBridge.instance.shareFileBytes(
            bytes: data,
            filename: filename,
            mimeType: mime,
          );
          if (!ok && !GrassBagAppleNativeUi.isMacOs) {
            _showToast('调用系统分享失败', tone: ToastTone.warn);
          }
          return;
        }
        if (downloadWebBytes(filename, data, mimeType: mime)) {
          _showToast(kIsWeb ? '已下载 $filename' : '已导出至下载目录 · $filename');
          return;
        }
      }
      if (item.url != null && item.url!.isNotEmpty) {
        await Clipboard.setData(ClipboardData(text: item.url!));
        _showToast('已复制图片链接');
      } else {
        _showToast('当前环境暂不支持系统分享', tone: ToastTone.warn);
      }
    } finally {
      if (mounted) setState(() => _busyAction = false);
    }
  }

  void _copyUrl() {
    final url = _activeItem.url;
    if (url == null || url.isEmpty) return;
    Clipboard.setData(ClipboardData(text: url));
    _flashTimer?.cancel();
    setState(() => _copiedUrl = true);
    _showToast('已复制图片链接');
    _flashTimer = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _copiedUrl = false);
    });
  }

  void _goRelativePage(int delta) {
    final next = (_currentIndex + delta).clamp(0, widget.items.length - 1);
    if (next == _currentIndex) return;
    if (GrassBagMotion.reduceMotion(context)) {
      _pageCtrl.jumpToPage(next);
    } else {
      _pageCtrl.animateToPage(
        next,
        duration: const Duration(milliseconds: 240),
        curve: Curves.easeOutCubic,
      );
    }
  }

  void _onVerticalDragUpdate(DragUpdateDetails d) {
    if (_isZoomed) return;
    // Zero full-tree setState! Updates isolated 2D drag springs at 120Hz.
    final nextY = _dragSpring.value + d.delta.dy;
    _dragSpring.setValue(nextY);
    _dragXSpring.setValue((_dragXSpring.value + d.delta.dx * 0.42).clamp(-64.0, 64.0));
    final past = nextY.abs() > 110.0;
    if (past && !_crossedDragDismiss) {
      _crossedDragDismiss = true;
      GrassBagHaptics.selection();
    } else if (!past && _crossedDragDismiss) {
      _crossedDragDismiss = false;
    }
  }

  void _onVerticalDragEnd(DragEndDetails d) {
    if (_isZoomed) return;
    _crossedDragDismiss = false;
    final vel = d.primaryVelocity ?? 0.0;
    final y = _dragSpring.value;
    final reduceMotion = GrassBagMotion.reduceMotion(context);
    if (y.abs() > 110.0 || vel.abs() > 620.0) {
      if (_activeItem.heroTag == null && !reduceMotion) {
        final dir = y != 0 ? y.sign : (vel >= 0 ? 1.0 : -1.0);
        _dragSpring.animateTo(y + dir * 180.0, fromVelocity: vel);
      }
      Navigator.of(context).pop();
    } else {
      if (reduceMotion) {
        _dragSpring.setValue(0.0);
        _dragXSpring.setValue(0.0);
      } else {
        _dragSpring.animateTo(0.0, fromVelocity: vel);
        _dragXSpring.animateTo(0.0);
      }
    }
  }

  void _onVerticalDragCancel() {
    _crossedDragDismiss = false;
    if (_dragSpring.value.abs() > 0.1 || _dragXSpring.value.abs() > 0.1) {
      if (GrassBagMotion.reduceMotion(context)) {
        _dragSpring.setValue(0.0);
        _dragXSpring.setValue(0.0);
      } else {
        _dragSpring.animateTo(0.0);
        _dragXSpring.animateTo(0.0);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final pad = MediaQuery.paddingOf(context);
    final bottomPad = pad.bottom;
    final isWide = MediaQuery.sizeOf(context).width >= 760;
    final reduceMotion = GrassBagMotion.reduceMotion(context);
    final hudDur = GrassBagMotion.duration(context, const Duration(milliseconds: 190));
    final isLightSurface = _surface.isLight;
    final ambientGlassTier = resolveAmbientGlassTier(context);
    final appTokens = GrassBagTokens.of(context);
    final surfaceTokens = GrassBagTokens.resolve(
      appTokens.accent,
      isLightSurface ? Brightness.light : Brightness.dark,
    );
    final hudFg = surfaceTokens.text;
    final hudMuted = surfaceTokens.text2;
    final hudPillBg = ambientGlassTier == GrassBagGlassTier.solid
        ? (isLightSurface ? const Color(0xF0FFFFFF) : const Color(0xE6151B26))
        : null;

    final item = _activeItem;
    final dim = _dimsByIndex[_currentIndex];
    final sizeLabel = item.bytes != null && item.bytes!.isNotEmpty
        ? formatPreviewBytes(item.bytes!.length)
        : '';

    final photoPager = ValueListenableBuilder<double>(
      valueListenable: _scaleNotifier,
      builder: (_, scaleVal, __) {
        final zoomed = scaleVal > 1.03;
        return PageView.builder(
          controller: _pageCtrl,
          physics: zoomed
              ? const NeverScrollableScrollPhysics()
              : const BouncingScrollPhysics(),
          itemCount: widget.items.length,
          onPageChanged: (idx) {
            _scaleNotifier.value = 1.0;
            setState(() {
              _currentIndex = idx;
              _savedFlash = false;
              _copiedUrl = false;
            });
          },
          itemBuilder: (ctx, idx) => _LightboxPhotoPage(
            key: _keyFor(idx),
            item: widget.items[idx],
            isLightSurface: isLightSurface,
            onToggleHud: _toggleHudVisibility,
            onScaleChanged: (scale) {
              if (idx == _currentIndex && (scale - _scaleNotifier.value).abs() > 0.015) {
                _scaleNotifier.value = scale;
              }
            },
            onDimensionsResolved: (sz) {
              if (_dimsByIndex[idx] != sz && mounted) {
                setState(() => _dimsByIndex[idx] = sz);
              }
            },
          ),
        );
      },
    );

    return Theme(
      data: surfaceTokens.toMaterialTheme(),
      child: AnnotatedRegion<SystemUiOverlayStyle>(
        value: isLightSurface
            ? SystemUiOverlayStyle.dark
            : SystemUiOverlayStyle.light,
        child: KeyboardListener(
          focusNode: _focusNode,
          autofocus: true,
          onKeyEvent: (ev) {
            if (ev is! KeyDownEvent) return;
            if (ev.logicalKey == LogicalKeyboardKey.escape) {
              Navigator.of(context).pop();
            } else if (ev.logicalKey == LogicalKeyboardKey.arrowLeft && widget.items.length > 1) {
              _goRelativePage(-1);
            } else if (ev.logicalKey == LogicalKeyboardKey.arrowRight && widget.items.length > 1) {
              _goRelativePage(1);
            } else if (ev.logicalKey == LogicalKeyboardKey.space) {
              _toggleHudVisibility();
            } else if (ev.logicalKey == LogicalKeyboardKey.digit0) {
              _keyFor(_currentIndex).currentState?.resetZoom();
            }
          },
          child: Material(
            type: MaterialType.transparency,
            child: Stack(
              fit: StackFit.expand,
              children: [
                // Full-bleed studio backdrop (`SizedBox.expand` + `StackFit.expand` guarantees
                // 100% viewport coverage so underlying chat messages NEVER bleed through!).
                Positioned.fill(
                  child: RepaintBoundary(
                    child: ListenableBuilder(
                      listenable: _dragSpring,
                      child: AnimatedSwitcher(
                        duration: GrassBagMotion.duration(
                          context,
                          const Duration(milliseconds: 200),
                        ),
                        layoutBuilder: (currentChild, previousChildren) => Stack(
                          fit: StackFit.expand,
                          children: <Widget>[
                            ...previousChildren,
                            if (currentChild != null) currentChild,
                          ],
                        ),
                        child: switch (_surface) {
                          GrassBagImagePreviewSurface.dark => const SizedBox.expand(
                              key: ValueKey('lb-surf-dark'),
                              child: ColoredBox(color: Color(0xFC080B11)),
                            ),
                          GrassBagImagePreviewSurface.light => const SizedBox.expand(
                              key: ValueKey('lb-surf-light'),
                              child: ColoredBox(color: Color(0xFCF4F6FA)),
                            ),
                          GrassBagImagePreviewSurface.darkGrid => const SizedBox.expand(
                              key: ValueKey('lb-surf-dark-grid'),
                              child: CustomPaint(
                                painter: _CheckerboardBackdropPainter(isDark: true),
                              ),
                            ),
                          GrassBagImagePreviewSurface.lightGrid => const SizedBox.expand(
                              key: ValueKey('lb-surf-light-grid'),
                              child: CustomPaint(
                                painter: _CheckerboardBackdropPainter(isDark: false),
                              ),
                            ),
                        },
                      ),
                      builder: (_, child) {
                        final p = (_dragSpring.value.abs() / 320.0).clamp(0.0, 1.0);
                        final alpha = (1.0 - p * 0.78).clamp(0.16, 1.0);
                        return GrassBagControlledOpacity(opacity: alpha, child: child);
                      },
                    ),
                  ),
                ),
                // Swipeable multi-image photo stage: detaches outer vertical-drag dismiss whenever
                // zoomed (`scale > 1.03`) OR multi-touch pinching (`>= 2` pointers) so 360° zoomed
                // panning and 2-finger pinch-zoom NEVER lose the GestureArena!
                Positioned.fill(
                  child: Listener(
                    behavior: HitTestBehavior.translucent,
                    onPointerDown: (e) {
                      _activePointerIds.add(e.pointer);
                      if (_pointerCountNotifier.value != _activePointerIds.length) {
                        _pointerCountNotifier.value = _activePointerIds.length;
                      }
                      if (_activePointerIds.length >= 2 &&
                          (_dragSpring.value.abs() > 0.1 || _dragXSpring.value.abs() > 0.1)) {
                        _onVerticalDragCancel();
                      }
                    },
                    onPointerUp: (e) {
                      _activePointerIds.remove(e.pointer);
                      if (_pointerCountNotifier.value != _activePointerIds.length) {
                        _pointerCountNotifier.value = _activePointerIds.length;
                      }
                    },
                    onPointerCancel: (e) {
                      _activePointerIds.remove(e.pointer);
                      if (_pointerCountNotifier.value != _activePointerIds.length) {
                        _pointerCountNotifier.value = _activePointerIds.length;
                      }
                    },
                    child: ListenableBuilder(
                      listenable: Listenable.merge([_scaleNotifier, _pointerCountNotifier]),
                      child: ListenableBuilder(
                        listenable: Listenable.merge([_dragSpring, _dragXSpring]),
                        child: photoPager,
                        builder: (_, child) {
                          final y = _dragSpring.value;
                          final x = _dragXSpring.value;
                          final p = (y.abs() / 320.0).clamp(0.0, 1.0);
                          final s = (1.0 - p * 0.14).clamp(0.84, 1.0);
                          return Transform.translate(
                            offset: Offset(x, y),
                            child: Transform.scale(scale: s, child: child),
                          );
                        },
                      ),
                      builder: (_, stageChild) {
                        final allowDismissDrag =
                            _scaleNotifier.value <= 1.03 && _pointerCountNotifier.value <= 1;
                        return GestureDetector(
                          behavior: HitTestBehavior.translucent,
                          onVerticalDragUpdate: allowDismissDrag ? _onVerticalDragUpdate : null,
                          onVerticalDragEnd: allowDismissDrag ? _onVerticalDragEnd : null,
                          onVerticalDragCancel: allowDismissDrag ? _onVerticalDragCancel : null,
                          child: stageChild,
                        );
                      },
                    ),
                  ),
                ),
              // Desktop / wide-screen gallery navigation arrows (genuine Liquid Glass via
              // GrassBagMaterializeTransition — zero OpacityLayer wrapping BackdropFilter!)
              if (isWide && widget.items.length > 1) ...[
                if (_currentIndex > 0)
                  Positioned(
                    left: 18,
                    top: 0,
                    bottom: 0,
                    child: Center(
                      child: AnimatedBuilder(
                        animation: _hudCtrl,
                        child: GrassBagMaterializeTransition(
                          animation: _hudCtrl,
                          tier: ambientGlassTier,
                          scaleFrom: 0.92,
                          child: GrassBagGlassCircleButton(
                            icon: CupertinoIcons.chevron_left,
                            size: 44,
                            iconSize: 18,
                            iconColor: hudFg,
                            tintColor: hudPillBg,
                            tooltip: '上一张',
                            tier: ambientGlassTier,
                            onTap: () => _goRelativePage(-1),
                          ),
                        ),
                        builder: (_, child) => IgnorePointer(
                          ignoring: _hudCtrl.value < 0.25,
                          child: child,
                        ),
                      ),
                    ),
                  ),
                if (_currentIndex < widget.items.length - 1)
                  Positioned(
                    right: 18,
                    top: 0,
                    bottom: 0,
                    child: Center(
                      child: AnimatedBuilder(
                        animation: _hudCtrl,
                        child: GrassBagMaterializeTransition(
                          animation: _hudCtrl,
                          tier: ambientGlassTier,
                          scaleFrom: 0.92,
                          child: GrassBagGlassCircleButton(
                            icon: CupertinoIcons.chevron_right,
                            size: 44,
                            iconSize: 18,
                            iconColor: hudFg,
                            tintColor: hudPillBg,
                            tooltip: '下一张',
                            tier: ambientGlassTier,
                            onTap: () => _goRelativePage(1),
                          ),
                        ),
                        builder: (_, child) => IgnorePointer(
                          ignoring: _hudCtrl.value < 0.25,
                          child: child,
                        ),
                      ),
                    ),
                  ),
              ],
              // Top and bottom HUDs have a legibility gradient behind Clear.
              // The wide side arrows over unprotected pixels stay Regular.
              // Top HUD gradient & title / gallery counter / Liquid Glass close button
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: AnimatedBuilder(
                  animation: _hudCtrl,
                  child: Stack(
                    children: [
                      Positioned.fill(
                        child: FadeTransition(
                          opacity: _hudCtrl,
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.topCenter,
                                end: Alignment.bottomCenter,
                                colors: isLightSurface
                                    ? [
                                        const Color(0xDCF4F6FA),
                                        const Color(0x80F4F6FA),
                                        Colors.transparent,
                                      ]
                                    : [
                                        Colors.black.withValues(alpha: 0.72),
                                        Colors.black.withValues(alpha: 0.28),
                                        Colors.transparent,
                                      ],
                              ),
                            ),
                          ),
                        ),
                      ),
                      if (GrassBagAppleNativeUi.isMacOs)
                        const Positioned(
                          top: 0,
                          left: 0,
                          right: 0,
                          child: GbMacTitlebarStrip(height: 28),
                        ),
                      Padding(
                        padding: EdgeInsets.fromLTRB(
                          16,
                          GbViewportMetrics.of(context).headerTopOffset,
                          16,
                          18,
                        ),
                        child: GrassBagMaterializeTransition(
                          animation: _hudCtrl,
                          tier: ambientGlassTier,
                          alignment: Alignment.topCenter,
                          scaleFrom: 1.0,
                          child: Row(
                            children: [
                              if (widget.items.length > 1) ...[
                                GrassBagGlass(
                                  tier: ambientGlassTier,
                                  borderRadius: 999,
                                  clearGlass: true,
                                  tintColor: hudPillBg,
                                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                                  child: Text(
                                    '${_currentIndex + 1} / ${widget.items.length}',
                                    style: TextStyle(
                                      color: hudFg,
                                      fontSize: 12,
                                      fontWeight: FontWeight.w700,
                                      fontFeatures: const [FontFeature.tabularFigures()],
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 10),
                              ],
                              Expanded(
                                child: FadeTransition(
                                  opacity: resolveEffectiveGlassTier(context, ambientGlassTier) ==
                                          GrassBagGlassTier.solid
                                      ? kAlwaysCompleteAnimation
                                      : _hudCtrl,
                                  child: Text(
                                    item.title?.trim().isNotEmpty == true
                                        ? item.title!.trim()
                                        : '图片预览',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: hudFg,
                                      fontSize: 14.5,
                                      fontWeight: FontWeight.w600,
                                      shadows: isLightSurface
                                          ? null
                                          : const [
                                              Shadow(color: Color(0x88000000), blurRadius: 6),
                                            ],
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 10),
                              GrassBagGlassCircleButton(
                                icon: CupertinoIcons.xmark,
                                size: 44,
                                iconSize: 16,
                                iconColor: hudFg,
                                tintColor: hudPillBg,
                                clearGlass: true,
                                tooltip: '关闭预览',
                                tier: ambientGlassTier,
                                onTap: () => Navigator.of(context).pop(),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                  builder: (_, child) {
                    final v = _hudCtrl.value;
                    return IgnorePointer(
                      ignoring: v < 0.25,
                      child: Transform.translate(
                        offset: Offset(0, reduceMotion ? 0.0 : (1.0 - v) * -12.0),
                        child: child,
                      ),
                    );
                  },
                ),
              ),
              // Bottom HUD: metadata readout + Liquid Glass surface switcher / Save / Share / Copy URL
              Positioned(
                bottom: 0,
                left: 0,
                right: 0,
                child: AnimatedBuilder(
                  animation: _hudCtrl,
                  builder: (_, child) {
                    final v = _hudCtrl.value;
                    return IgnorePointer(
                      ignoring: v < 0.25,
                      child: Transform.translate(
                        offset: Offset(0, reduceMotion ? 0.0 : (1.0 - v) * 12.0),
                        child: child,
                      ),
                    );
                  },
                  child: Stack(
                    children: [
                      Positioned.fill(
                        child: FadeTransition(
                          opacity: _hudCtrl,
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.bottomCenter,
                                end: Alignment.topCenter,
                                colors: isLightSurface
                                    ? [
                                        const Color(0xE8F4F6FA),
                                        const Color(0x90F4F6FA),
                                        Colors.transparent,
                                      ]
                                    : [
                                        Colors.black.withValues(alpha: 0.78),
                                        Colors.black.withValues(alpha: 0.32),
                                        Colors.transparent,
                                      ],
                              ),
                            ),
                          ),
                        ),
                      ),
                      Padding(
                        padding: EdgeInsets.fromLTRB(16, 20, 16, bottomPad + 14),
                        child: GrassBagMaterializeTransition(
                          animation: _hudCtrl,
                          tier: ambientGlassTier,
                          alignment: Alignment.bottomCenter,
                          scaleFrom: 1.0,
                          child: ValueListenableBuilder<double>(
                            valueListenable: _scaleNotifier,
                            builder: (_, scaleVal, __) {
                              final metaParts = <String>[
                                if (dim != null) '${dim.width.round()} × ${dim.height.round()}',
                                if (sizeLabel.isNotEmpty) sizeLabel,
                                if (scaleVal > 1.03) '${scaleVal.toStringAsFixed(1)}×',
                              ];
                              return Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (metaParts.isNotEmpty) ...[
                                    FadeTransition(
                                      opacity: resolveEffectiveGlassTier(
                                                context,
                                                ambientGlassTier,
                                              ) ==
                                              GrassBagGlassTier.solid
                                          ? kAlwaysCompleteAnimation
                                          : _hudCtrl,
                                      child: Text(
                                        metaParts.join(' · '),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          color: hudMuted,
                                          fontSize: 11.8,
                                          fontWeight: FontWeight.w500,
                                          fontFeatures: const [FontFeature.tabularFigures()],
                                        ),
                                      ),
                                    ),
                                    const SizedBox(height: 10),
                                  ],
                                  SingleChildScrollView(
                                    scrollDirection: Axis.horizontal,
                                    clipBehavior: Clip.none,
                                    physics: const BouncingScrollPhysics(),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        AnimatedSize(
                                          duration: hudDur,
                                          curve: Curves.easeOutCubic,
                                          child: scaleVal > 1.05
                                              ? Padding(
                                                  padding: const EdgeInsets.only(right: 8),
                                                  child: _LightboxHudPill(
                                                    icon: CupertinoIcons.arrow_down_right_arrow_up_left,
                                                    label: '1× 还原',
                                                    fg: hudFg,
                                                    bg: hudPillBg,
                                                    onTap: () =>
                                                        _keyFor(_currentIndex).currentState?.resetZoom(),
                                                  ),
                                                )
                                              : const SizedBox.shrink(),
                                        ),
                                        _LightboxSurfaceSelectorPill(
                                          selected: _surface,
                                          tier: ambientGlassTier,
                                          fg: hudFg,
                                          bg: hudPillBg,
                                          onSelect: _selectSurface,
                                        ),
                                        if (item.url != null && item.url!.isNotEmpty) ...[
                                          const SizedBox(width: 8),
                                          _LightboxHudPill(
                                            icon: _copiedUrl
                                                ? CupertinoIcons.checkmark
                                                : CupertinoIcons.link,
                                            label: _copiedUrl ? '已复制' : '复制链接',
                                            fg: _copiedUrl ? surfaceTokens.ok : hudFg,
                                            bg: hudPillBg,
                                            onTap: _copyUrl,
                                          ),
                                        ],
                                        const SizedBox(width: 8),
                                        _LightboxHudPill(
                                          icon: CupertinoIcons.share,
                                          label: '分享',
                                          fg: hudFg,
                                          bg: hudPillBg,
                                          busy: _busyAction,
                                          onTap: _shareImage,
                                        ),
                                        const SizedBox(width: 8),
                                        _LightboxHudPill(
                                          icon: _savedFlash
                                              ? CupertinoIcons.checkmark_alt
                                              : CupertinoIcons.arrow_down_to_line,
                                          label: _savedFlash ? '已保存' : '保存',
                                          fg: _savedFlash ? surfaceTokens.ok : hudFg,
                                          bg: hudPillBg,
                                          busy: _busyAction,
                                          onTap: _saveImage,
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              );
                            },
                          ),
                        ),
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
    );
  }
}

class _LightboxSurfaceSelectorPill extends StatelessWidget {
  const _LightboxSurfaceSelectorPill({
    required this.selected,
    required this.tier,
    required this.fg,
    required this.bg,
    required this.onSelect,
  });

  final GrassBagImagePreviewSurface selected;
  final GrassBagGlassTier tier;
  final Color fg;
  final Color? bg;
  final ValueChanged<GrassBagImagePreviewSurface> onSelect;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return GrassBagGlass(
      tier: tier,
      borderRadius: 999,
      height: 38,
      clearGlass: true,
      tintColor: bg,
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final opt in GrassBagImagePreviewSurface.values)
            Semantics(
              button: true,
              selected: selected == opt,
              label: '${opt.shortLabel}背景',
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => onSelect(opt),
                child: AnimatedContainer(
                  key: ValueKey('lightbox-surf-opt-${opt.name}'),
                  duration: const Duration(milliseconds: 160),
                  curve: Curves.easeOutCubic,
                  height: 30,
                  padding: const EdgeInsets.symmetric(horizontal: 8.5),
                  decoration: ShapeDecoration(
                    color: selected == opt
                        ? (t.isDark
                            ? Colors.white.withValues(alpha: 0.18)
                            : Colors.black.withValues(alpha: 0.09))
                        : (t.isDark
                            ? Colors.white.withValues(alpha: 0.0)
                            : Colors.black.withValues(alpha: 0.0)),
                    shape: const StadiumBorder(),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _SurfaceMiniSwatch(surface: opt, isSelected: selected == opt),
                      const SizedBox(width: 4.5),
                      Text(
                        opt.shortLabel,
                        style: TextStyle(
                          color: selected == opt ? fg : fg.withValues(alpha: 0.74),
                          fontSize: 11.8,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _SurfaceMiniSwatch extends StatelessWidget {
  const _SurfaceMiniSwatch({required this.surface, required this.isSelected});

  final GrassBagImagePreviewSurface surface;
  final bool isSelected;

  @override
  Widget build(BuildContext context) {
    final borderColor = surface.isLight
        ? Colors.black.withValues(alpha: isSelected ? 0.18 : 0.11)
        : Colors.white.withValues(alpha: isSelected ? 0.28 : 0.16);
    return Container(
      width: 12,
      height: 12,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: switch (surface) {
          GrassBagImagePreviewSurface.dark => const Color(0xFF0A0E15),
          GrassBagImagePreviewSurface.light => const Color(0xFFF5F7FB),
          GrassBagImagePreviewSurface.darkGrid => const Color(0xFF1A202C),
          GrassBagImagePreviewSurface.lightGrid => const Color(0xFFE7ECF4),
        },
        border: Border.all(color: borderColor, width: 0.5),
      ),
      child: (surface == GrassBagImagePreviewSurface.darkGrid ||
              surface == GrassBagImagePreviewSurface.lightGrid)
          ? ClipOval(
              child: CustomPaint(
                painter: _MiniGridDotPainter(isDark: surface == GrassBagImagePreviewSurface.darkGrid),
              ),
            )
          : null,
    );
  }
}

class _MiniGridDotPainter extends CustomPainter {
  const _MiniGridDotPainter({required this.isDark});

  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    final halfW = size.width / 2;
    final halfH = size.height / 2;
    final alt = Paint()..color = isDark ? const Color(0xFF333E52) : const Color(0xFFC5CEDD);
    canvas.drawRect(Rect.fromLTWH(0, 0, halfW, halfH), alt);
    canvas.drawRect(Rect.fromLTWH(halfW, halfH, halfW, halfH), alt);
  }

  @override
  bool shouldRepaint(covariant _MiniGridDotPainter old) => old.isDark != isDark;
}

class _LightboxHudPill extends StatelessWidget {
  const _LightboxHudPill({
    required this.icon,
    required this.label,
    required this.fg,
    this.bg,
    required this.onTap,
    this.busy = false,
  });

  final IconData icon;
  final String label;
  final Color fg;
  final Color? bg;
  final VoidCallback onTap;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final tier = resolveAmbientGlassTier(context);
    return Semantics(
      button: true,
      enabled: !busy,
      label: label,
      child: GrassBagGlassPillButton(
        tier: tier,
        height: 38,
        clearGlass: true,
        tintColor: bg,
        padding: const EdgeInsets.symmetric(horizontal: 13),
        onTap: busy ? () {} : onTap,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (busy)
              GrassBagActivityIndicator(radius: 6, color: fg)
            else
              Icon(icon, size: 14, color: fg),
            const SizedBox(width: 5.5),
            Text(
              label,
              style: TextStyle(
                color: fg,
                fontSize: 12.2,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _LightboxPhotoPage extends StatefulWidget {
  const _LightboxPhotoPage({
    super.key,
    required this.item,
    required this.isLightSurface,
    required this.onToggleHud,
    required this.onScaleChanged,
    required this.onDimensionsResolved,
  });

  final GrassBagImagePreviewItem item;
  final bool isLightSurface;
  final VoidCallback onToggleHud;
  final ValueChanged<double> onScaleChanged;
  final ValueChanged<Size> onDimensionsResolved;

  @override
  State<_LightboxPhotoPage> createState() => _LightboxPhotoPageState();
}

class _LightboxPhotoPageState extends State<_LightboxPhotoPage>
    with SingleTickerProviderStateMixin {
  final TransformationController _transformCtrl = TransformationController();
  late final AnimationController _zoomCtrl;
  late final CurvedAnimation _zoomCurve;
  Animation<Matrix4>? _zoomAnim;
  Offset _doubleTapLocalPos = Offset.zero;
  Size _viewportSize = Size.zero;
  int _retryNonce = 0;

  ImageStream? _infoStream;
  ImageStreamListener? _infoListener;

  @override
  void initState() {
    super.initState();
    _zoomCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 240),
    )..addListener(() {
        final anim = _zoomAnim;
        if (anim != null) {
          _transformCtrl.value = anim.value;
          widget.onScaleChanged(_currentScale);
        }
      });
    _zoomCurve = CurvedAnimation(parent: _zoomCtrl, curve: Curves.easeOutBack);
    _transformCtrl.addListener(_handleTransformChange);
    _resolveNaturalDimensions();
  }

  @override
  void didUpdateWidget(covariant _LightboxPhotoPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.item.bytes != widget.item.bytes ||
        oldWidget.item.url != widget.item.url) {
      _transformCtrl.value = Matrix4.identity();
      _resolveNaturalDimensions();
    }
  }

  void _disposeInfoStream() {
    if (_infoStream != null && _infoListener != null) {
      _infoStream!.removeListener(_infoListener!);
    }
    _infoStream = null;
    _infoListener = null;
  }

  void _resolveNaturalDimensions() {
    _disposeInfoStream();
    final ImageProvider? provider = widget.item.bytes != null && widget.item.bytes!.isNotEmpty
        ? MemoryImage(widget.item.bytes!)
        : (widget.item.url != null && widget.item.url!.isNotEmpty
            ? NetworkImage(widget.item.url!)
            : null);
    if (provider == null) return;
    final stream = provider.resolve(ImageConfiguration.empty);
    final listener = ImageStreamListener(
      (ImageInfo info, bool _) {
        final sz = Size(info.image.width.toDouble(), info.image.height.toDouble());
        if (sz.width > 0 && sz.height > 0) {
          widget.onDimensionsResolved(sz);
        }
      },
      onError: (_, __) {},
    );
    _infoStream = stream;
    _infoListener = listener;
    stream.addListener(listener);
  }

  void _handleTransformChange() {
    widget.onScaleChanged(_currentScale);
  }

  double get _currentScale => _transformCtrl.value.getMaxScaleOnAxis();

  void resetZoom() {
    _animateMatrixTo(Matrix4.identity());
  }

  void _animateMatrixTo(Matrix4 end) {
    if (mounted && GrassBagMotion.reduceMotion(context)) {
      _transformCtrl.value = end;
      widget.onScaleChanged(_currentScale);
      return;
    }
    final begin = Matrix4.copy(_transformCtrl.value);
    _zoomAnim = Matrix4Tween(begin: begin, end: end).animate(_zoomCurve);
    _zoomCtrl.forward(from: 0.0);
  }

  void _toggleDoubleTapZoom() {
    if (_currentScale > 1.05) {
      _animateMatrixTo(Matrix4.identity());
      return;
    }
    const targetScale = 2.5;
    final vw = _viewportSize.width;
    final vh = _viewportSize.height;
    var tx = -_doubleTapLocalPos.dx * (targetScale - 1.0);
    var ty = -_doubleTapLocalPos.dy * (targetScale - 1.0);
    if (vw > 0 && vh > 0) {
      tx = tx.clamp(-vw * (targetScale - 1.0), 0.0);
      ty = ty.clamp(-vh * (targetScale - 1.0), 0.0);
    }
    final end = Matrix4.identity()
      ..translateByDouble(tx, ty, 0.0, 1.0)
      ..scaleByDouble(targetScale, targetScale, 1.0, 1.0);
    _animateMatrixTo(end);
  }

  void _retryNetworkImage() {
    final url = widget.item.url;
    if (url != null && url.isNotEmpty) {
      PaintingBinding.instance.imageCache.evict(NetworkImage(url));
    }
    setState(() => _retryNonce++);
    _resolveNaturalDimensions();
  }

  @override
  void dispose() {
    _disposeInfoStream();
    _transformCtrl.removeListener(_handleTransformChange);
    _zoomCurve.dispose();
    _zoomCtrl.dispose();
    _transformCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final fg = widget.isLightSurface ? const Color(0xFF1F2937) : Colors.white;
    final muted = widget.isLightSurface ? const Color(0xFF64748B) : Colors.white70;

    return LayoutBuilder(
      builder: (ctx, box) {
        _viewportSize = box.biggest;
        return GestureDetector(
          behavior: HitTestBehavior.translucent,
          onTap: widget.onToggleHud,
          onDoubleTapDown: (d) => _doubleTapLocalPos = d.localPosition,
          onDoubleTap: _toggleDoubleTapZoom,
          child: InteractiveViewer(
            transformationController: _transformCtrl,
            clipBehavior: Clip.none,
            minScale: 0.75,
            maxScale: 5.0,
            onInteractionStart: (_) {
              if (_zoomCtrl.isAnimating) _zoomCtrl.stop();
            },
            onInteractionEnd: (_) {
              if (_currentScale < 0.99) {
                _animateMatrixTo(Matrix4.identity());
              }
            },
            child: Center(
              child: () {
                final Widget img = widget.item.bytes != null && widget.item.bytes!.isNotEmpty
                    ? Image.memory(
                        widget.item.bytes!,
                        fit: BoxFit.contain,
                        gaplessPlayback: true,
                        filterQuality: FilterQuality.medium,
                        errorBuilder: (_, __, ___) => _buildErrorCard(fg, muted, allowRetry: false),
                      )
                    : Image.network(
                        widget.item.url!,
                        key: ValueKey('lightbox-net-${widget.item.url}-$_retryNonce'),
                        headers: ProviderScope.containerOf(ctx, listen: false)
                            .read(appProvider.notifier)
                            .buildActiveHostImageHeaders(widget.item.url!),
                        fit: BoxFit.contain,
                        filterQuality: FilterQuality.medium,
                        loadingBuilder: (_, child, progress) {
                          if (progress == null) return child;
                          final total = progress.expectedTotalBytes;
                          final pct = total != null && total > 0
                              ? (progress.cumulativeBytesLoaded / total).clamp(0.0, 1.0)
                              : null;
                          final isLight = widget.isLightSurface;
                          final accent = GrassBagTokens.of(ctx).primary;
                          if (pct != null) {
                            return GrassBagGlassProgressRing(
                              value: pct,
                              size: 56,
                              strokeWidth: 2.8,
                              color: isLight ? accent : Colors.white.withValues(alpha: 0.94),
                              trackColor: isLight
                                  ? Colors.black.withValues(alpha: 0.09)
                                  : Colors.white.withValues(alpha: 0.16),
                              surfaceColor: isLight
                                  ? Colors.white.withValues(alpha: 0.62)
                                  : Colors.white.withValues(alpha: 0.09),
                              rimColor: isLight
                                  ? Colors.white.withValues(alpha: 0.85)
                                  : Colors.white.withValues(alpha: 0.24),
                              centerLabel: '${(pct * 100).round()}%',
                              centerLabelColor: fg,
                              centerLabelSize: 12.5,
                              semanticLabel: '大图加载进度',
                            );
                          }
                          return GrassBagActivityIndicator(radius: 13, color: fg);
                        },
                        errorBuilder: (_, __, ___) => _buildErrorCard(fg, muted, allowRetry: true),
                      );
                final tag = widget.item.heroTag;
                return tag != null ? Hero(tag: tag, child: img) : img;
              }(),
            ),
          ),
        );
      },
    );
  }

  Widget _buildErrorCard(Color fg, Color muted, {required bool allowRetry}) {
    return Container(
      margin: const EdgeInsets.all(24),
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 18),
      decoration: ShapeDecoration(
        color: widget.isLightSurface
            ? Colors.black.withValues(alpha: 0.045)
            : Colors.white.withValues(alpha: 0.075),
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(18),
          side: BorderSide(
            color: fg.withValues(alpha: widget.isLightSurface ? 0.07 : 0.10),
            width: 0.5,
          ),
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(CupertinoIcons.exclamationmark_triangle, size: 24, color: muted),
          const SizedBox(height: 8),
          Text(
            allowRetry ? '图片加载失败' : '图片解码失败',
            style: TextStyle(color: fg, fontSize: 14, fontWeight: FontWeight.w600),
          ),
          if (allowRetry) ...[
            const SizedBox(height: 12),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _LightboxHudPill(
                  icon: CupertinoIcons.refresh,
                  label: '重试加载',
                  fg: fg,
                  bg: fg.withValues(alpha: 0.12),
                  onTap: _retryNetworkImage,
                ),
                if (widget.item.url != null && widget.item.url!.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  _LightboxHudPill(
                    icon: CupertinoIcons.arrow_up_right_square,
                    label: '浏览器打开',
                    fg: fg,
                    bg: fg.withValues(alpha: 0.12),
                    onTap: () {
                      final u = widget.item.url!;
                      if (!openUrlInNewTab(u) &&
                          GrassBagNativeBridge.instance.hasNativeChannel) {
                        GrassBagNativeBridge.instance.openExternalUrl(u);
                      }
                    },
                  ),
                ],
              ],
            ),
          ],
        ],
      ),
    );
  }
}

Future<bool> _confirmContainerRebuild(BuildContext context, NativeRuntimeStatus rt) {
  final isIosLocal = GrassBagNativeBridge.instance.isIosNative;
  final isIosLightweight = isIosLocal && rt.executorMode == 'nodemobile-only';
  final distro = isIosLightweight ? '本机引擎' : (isIosLocal ? 'Alpine' : 'Ubuntu');
  final download = switch (rt.runtimeDelivery) {
    'bundled' => '从安装包重建，无需下载。',
    'verified-cache' => '本地安装包已校验，无需下载。',
    _ when rt.hasCompleteBootstrapCache => '将校验缓存，校验失败时会重新下载受影响的文件。',
    _ when rt.hasPartialDownload => '还需下载约 ${rt.formattedDownloadSize}。缓存校验失败时可能需要重新下载。',
    _ => '预计下载约 ${rt.formattedDownloadSize}。',
  };
  final stopScope = isIosLightweight
      ? '将停止引擎并重建 $distro'
      : '将停止引擎、关闭终端并重建 $distro';
  final otherChangesNote = isIosLightweight
      ? '运行时缓存和其他临时改动可能丢失。'
      : '容器内其他位置的改动可能丢失。';
  return showGrassBagConfirmDialog(
    context,
    title: isIosLightweight ? '保留 /root 重建本机引擎？' : '保留 /root 重建容器？',
    message: '$stopScope。/root 下的项目、密钥和对话会保留，'
        '$otherChangesNote\n\n$download${rt.isMeteredNetwork ? '当前网络按流量计费。' : ''}',
    confirmLabel: '开始重建',
    isDestructive: true,
  );
}

/// Starts local Android Ubuntu + Node 24 + DSH bootstrap, prompting for explicit
/// confirmation first when the thin APK needs an online download over a metered
/// (cellular / hotspot) network, or always when triggered implicitly (e.g. tapping
/// Send / a suggestion card before downloading).
Future<void> triggerLocalRuntimeBootstrapWithGuard(
  BuildContext context,
  WidgetRef ref, {
  bool requireConfirmForRemote = false,
  bool rebuild = false,
  String? implicitContextHint,
  // Chat can be replaced while reading native status or awaiting consent.
  // Other entry points (e.g. Settings) intentionally don't require a chat.
  bool Function(NativeRuntimeStatus)? stillApplicable,
  // A hosting sheet can close once the user has actually approved deployment.
  VoidCallback? onApproved,
}) async {
  final native = GrassBagNativeBridge.instance;
  final ctrl = ref.read(appProvider.notifier);
  if (rebuild && !native.supportsMobileContainer) return;
  if (native.supportsMobileContainer) {
    final coreEpoch = ctrl.bootstrapCoreEpoch;
    if (!ctrl.containerMaintenanceStillAvailable(coreEpoch)) return;
    // The same network must cover both reads AND the time spent deciding.
    final networkEpoch = ctrl.bootstrapNetworkEpoch;
    Future<NativeRuntimeStatus?> currentRequest() async {
      final fresh = await ctrl.readBootstrapStatus(forRebuild: rebuild);
      if (!context.mounted || (rebuild && ModalRoute.of(context)?.isCurrent == false)) return null;
      if (!ctrl.containerMaintenanceStillAvailable(coreEpoch)) return null;
      final offlineRebuild = rebuild && fresh != null && fresh.runtimeDelivery != 'remote';
      if (!offlineRebuild && networkEpoch != ctrl.bootstrapNetworkEpoch) {
        ctrl.showToast('网络已切换，请重新确认', tone: ToastTone.info);
        return null;
      }
      if (fresh == null) {
        ctrl.showToast(
          rebuild ? '无法确认重建信息，请检查网络后重试' : '无法确认本机部署状态，请重试',
          tone: rebuild ? ToastTone.warn : ToastTone.info,
        );
        return null;
      }
      if (fresh.localSetupState.isBlocked) {
        ctrl.showToast('本机运行不可用，可以改用远程连接。', tone: ToastTone.warn);
        return null;
      }
      if (rebuild && fresh.bootstrapActive) {
        ctrl.showToast('本机环境正在准备中，请稍后重试', tone: ToastTone.info);
        return null;
      }
      if (stillApplicable?.call(fresh) == false || fresh.bootstrapActive) return null;
      return fresh;
    }

    final rt = await currentRequest();
    if (rt == null || !context.mounted ||
        !ctrl.containerMaintenanceStillAvailable(coreEpoch)) {
      return;
    }
    // A zero-byte estimate can mean unverified cached files. Native may
    // redownload a corrupt archive, and older engines can omit the estimate.
    final confirmDownload = !rebuild && rt.bootstrapMayDownload && (rt.isMeteredNetwork || requireConfirmForRemote);
    if (rebuild && (!await _confirmContainerRebuild(context, rt) || !context.mounted)) return;
    if (confirmDownload) {
      final cached = rt.hasCompleteBootstrapCache;
      final title = rt.isMeteredNetwork
          ? '当前网络按流量计费'
          : (cached ? '校验并部署本机环境？' : '下载本机运行环境？');
      final prefix = (implicitContextHint != null && implicitContextHint.isNotEmpty)
          ? '$implicitContextHint。'
          : '';
      final amount = rt.formattedDownloadSize.isEmpty
          ? '下载量暂无法确认'
          : '${rt.hasPartialDownload ? '还需' : '预计'}下载约 ${rt.formattedDownloadSize}';
      final kernelShortName = ref.read(appProvider).kernel.kernelShortName;
      final isIosLightweight = native.isIosNative && rt.executorMode == 'nodemobile-only';
      final envSummary = isIosLightweight
          ? 'NodeMobile 运行环境（轻量模式）和 $kernelShortName'
          : '${native.isIosNative ? 'Alpine' : 'Ubuntu'}、Node 24 和 $kernelShortName';
      final detail = cached
          ? '先校验已缓存的安装包。校验失败时会重新下载受影响的文件。'
          : '本机环境包含 $envSummary。$amount，支持断点续传。';
      final ok = await showGrassBagConfirmDialog(
        context,
        title: title,
        message: '$prefix$detail${rt.isMeteredNetwork ? '下载可能产生流量费用。' : ''}是否继续？',
        cancelLabel: cached ? '暂不部署' : '暂不下载',
        confirmLabel: cached ? '校验并部署' : (rt.hasPartialDownload ? '继续下载' : '下载并部署'),
      );
      if (!ok || !context.mounted) return;
    }
    if (rebuild || confirmDownload) {
      // A cache file may have disappeared or the user may have changed the
      // mirror while the dialog was open. Never reuse the pre-dialog receipt.
      final approved = await currentRequest();
      if (approved == null || !context.mounted ||
          !ctrl.containerMaintenanceStillAvailable(coreEpoch)) {
        return;
      }
      if (!rt.sameBootstrapRequest(approved)) {
        ctrl.showToast('下载情况已变，请核对后重试', tone: ToastTone.info);
        await ctrl.refreshNativeStatus(skipAutoConnect: true, forceFresh: true);
        return;
      }
      if (rebuild) {
        await ctrl.rebuildLocalContainer(approved.rebuildToken);
        return;
      }
    }
    if (!context.mounted || !ctrl.containerMaintenanceStillAvailable(coreEpoch)) return;
  }
  onApproved?.call();
  await ctrl.bootstrapLocalRuntime();
}

/// Shows the Liquid Glass sheet for selecting or customizing the online runtime
/// download source (mirror failover presets or custom HTTP/HTTPS base URL).
void showRuntimeMirrorSheet(BuildContext context, WidgetRef ref) {
  final rt = ref.read(appProvider).nativeRuntimeStatus;
  showGrassBagSheet<void>(
    context,
    title: '运行环境下载源',
    subtitle: '安装前校验 SHA-256',
    icon: CupertinoIcons.cloud_download_fill,
    bodyBuilder: (sheetCtx) => _RuntimeMirrorSheetBody(
      initialMirror: rt.customRuntimeMirrorUrl,
      onClose: () => Navigator.of(sheetCtx).pop(),
    ),
  );
}

class _RuntimeMirrorSheetBody extends ConsumerStatefulWidget {
  const _RuntimeMirrorSheetBody({
    required this.initialMirror,
    required this.onClose,
  });

  final String initialMirror;
  final VoidCallback onClose;

  @override
  ConsumerState<_RuntimeMirrorSheetBody> createState() => _RuntimeMirrorSheetBodyState();
}

class _RuntimeMirrorSheetBodyState extends ConsumerState<_RuntimeMirrorSheetBody> {
  late final TextEditingController _ctrl;
  bool _saving = false;
  bool _readingTag = false;
  bool _retriedTag = false;
  bool get _busy => _saving || _readingTag;
  String? _errorText;

  // Keep the official route discoverable before the manifest arrives.
  // Never store a guessed URL or select a route automatically after a retry.
  List<({String label, String? sub, String? url})> _presets(String tag) => [
        (label: '自动择优（推荐）', sub: '下载失败时自动切换线路', url: ''),
        (label: '线路一', sub: null, url: 'https://gh-proxy.com'),
        (label: '线路二', sub: null, url: 'https://gh-proxy.org'),
        (
          label: 'GitHub 官方直连',
          sub: tag.isNotEmpty
              ? tag
              : _readingTag
                  ? '正在读取版本…'
                  : _retriedTag ? '未读到版本，点按重试' : '版本待确认，点按重试',
          url: tag.isEmpty ? null : 'https://github.com/moduqishi/grassbag/releases/download/$tag',
        ),
      ];

  Future<void> _refreshTag() async {
    if (_busy) return;
    setState(() => _readingTag = true);
    try {
      await ref.read(appProvider.notifier).refreshNativeStatus(skipAutoConnect: true, forceFresh: true);
    } finally {
      if (mounted) {
        setState(() {
          _readingTag = false;
          _retriedTag = true;
        });
      }
    }
  }

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: widget.initialMirror);
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Future<void> _applyMirror(String url) async {
    if (_busy) return;
    setState(() {
      _saving = true;
      _errorText = null;
    });
    final err = await ref.read(appProvider.notifier).setLocalRuntimeMirrorUrl(url);
    if (!mounted) return;
    if (err != null && err.isNotEmpty) {
      setState(() {
        _saving = false;
        _errorText = err;
      });
      return;
    }
    widget.onClose();
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final tier = ref.watch(appProvider.select((s) => s.glassTier));
    final tag = ref.watch(appProvider.select((s) => s.nativeRuntimeStatus.runtimeReleaseTag.trim()));
    final currentClean = ref.watch(appProvider.select((s) => s.nativeRuntimeStatus.customRuntimeMirrorUrl))
        .trim().replaceAll(RegExp(r'/+$'), '');
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GrassBagSheetSection(
          dividerIndent: 56,
          children: [
            for (final preset in _presets(tag))
              GrassBagListTile(
                leading: GrassBagSquircleIcon(
                  icon: preset.url == '' ? CupertinoIcons.sparkles : CupertinoIcons.cloud_download_fill,
                  color: preset.url == '' ? t.primary : t.ok,
                  size: 30,
                  iconSize: 15,
                  filled: currentClean == preset.url,
                ),
                title: Text(preset.label),
                subtitle: preset.sub == null ? null : Text(preset.sub!),
                trailing: currentClean == preset.url
                    ? Icon(CupertinoIcons.checkmark_circle_fill, size: 18, color: t.primary)
                    : null,
                onTap: _busy
                    ? null
                    : () => unawaited(preset.url == null ? _refreshTag() : _applyMirror(preset.url!)),
              ),
          ],
        ),
        const SizedBox(height: 14),
        Padding(
          padding: const EdgeInsets.only(left: 4),
          child: Text(
            '自定义镜像或局域网地址',
            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: t.text2),
          ),
        ),
        const SizedBox(height: 6),
        GrassBagTextField(
          controller: _ctrl,
          placeholder: 'https://mirror.example.com',
          keyboardType: TextInputType.url,
          textInputAction: TextInputAction.done,
          insideGlass: true,
          hasError: _errorText != null,
          fontSize: 13.2,
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
          onSubmitted: (_) => unawaited(_applyMirror(_ctrl.text)),
          onChanged: (_) {
            if (_errorText != null) setState(() => _errorText = null);
          },
        ),
        if (_errorText != null) ...[
          const SizedBox(height: 6),
          Text(
            _errorText!,
            style: TextStyle(fontSize: 12, color: t.err),
          ),
        ],
        const SizedBox(height: 6),
        Text(
          '支持直链目录或 GitHub 代理前缀，留空恢复自动。',
          style: TextStyle(fontSize: 11.5, height: 1.4, color: t.text3),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: GrassBagSecondaryGlassButton(
                label: '恢复自动',
                height: 42,
                tier: tier,
                insideGlass: true,
                enabled: !_busy,
                onTap: () => unawaited(_applyMirror('')),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: GrassBagPrimaryGlassButton(
                label: _saving ? '保存中…' : '保存下载源',
                icon: CupertinoIcons.checkmark_alt,
                height: 42,
                tier: tier,
                insideGlass: true,
                enabled: !_busy,
                onTap: () => unawaited(_applyMirror(_ctrl.text)),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

/// Determinate iOS 26/27 liquid-glass circular progress ring replacing bare
/// Material [CircularProgressIndicator] widgets.
///
/// Renders a delicate translucent frosted well, a vertical specular outer rim
/// hairline, a soft translucent track, and a smooth rounded-cap progress arc
/// with a subtle leading meniscus highlight. Supports an optional centered
/// `tabularFigures` percentage label for larger previews such as the lightbox.
class GrassBagGlassProgressRing extends StatelessWidget {
  const GrassBagGlassProgressRing({
    super.key,
    required this.value,
    this.size = 30.0,
    this.strokeWidth = 2.4,
    this.color,
    this.trackColor,
    this.rimColor,
    this.surfaceColor,
    this.centerLabel,
    this.centerLabelColor,
    this.centerLabelSize = 11.5,
    this.semanticLabel,
  });

  final double value;
  final double size;
  final double strokeWidth;
  final Color? color;
  final Color? trackColor;
  final Color? rimColor;
  final Color? surfaceColor;
  final String? centerLabel;
  final Color? centerLabelColor;
  final double centerLabelSize;
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final isDark = t.isDark;
    final clamped = value.isFinite ? value.clamp(0.0, 1.0) : 0.0;
    final reduceMotion = GrassBagMotion.reduceMotion(context);

    final arcColor = color ?? t.primary;
    final resolvedTrack = trackColor ??
        (isDark
            ? Colors.white.withValues(alpha: 0.14)
            : Colors.black.withValues(alpha: 0.08));
    final resolvedRim = rimColor ??
        Colors.white.withValues(alpha: isDark ? 0.20 : 0.72);
    final resolvedSurface = surfaceColor ??
        (isDark
            ? Colors.white.withValues(alpha: 0.06)
            : Colors.white.withValues(alpha: 0.50));
    final resolvedLabelColor = centerLabelColor ?? t.text;
    final label = centerLabel;
    final pctText = '${(clamped * 100).round()}%';

    final visual = RepaintBoundary(
      child: SizedBox(
        width: size,
        height: size,
        child: TweenAnimationBuilder<double>(
          tween: Tween<double>(end: clamped),
          duration: reduceMotion ? Duration.zero : const Duration(milliseconds: 140),
          curve: Curves.easeOutCubic,
          builder: (_, animatedValue, child) {
            return CustomPaint(
              painter: _GrassBagGlassProgressRingPainter(
                value: animatedValue,
                strokeWidth: strokeWidth,
                arcColor: arcColor,
                trackColor: resolvedTrack,
                rimColor: resolvedRim,
                surfaceColor: resolvedSurface,
                isDark: isDark,
              ),
              child: child,
            );
          },
          child: label == null
              ? null
              : ExcludeSemantics(
                  child: Center(
                    child: Padding(
                      padding: EdgeInsets.all(strokeWidth + 4),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          label,
                          maxLines: 1,
                          style: TextStyle(
                            color: resolvedLabelColor,
                            fontSize: centerLabelSize,
                            fontWeight: FontWeight.w600,
                            height: 1.0,
                            letterSpacing: -0.2,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
        ),
      ),
    );

    if (semanticLabel == null || semanticLabel!.isEmpty) {
      return visual;
    }
    return Semantics(
      label: semanticLabel,
      value: pctText,
      child: visual,
    );
  }
}

class _GrassBagGlassProgressRingPainter extends CustomPainter {
  const _GrassBagGlassProgressRingPainter({
    required this.value,
    required this.strokeWidth,
    required this.arcColor,
    required this.trackColor,
    required this.rimColor,
    required this.surfaceColor,
    required this.isDark,
  });

  final double value;
  final double strokeWidth;
  final Color arcColor;
  final Color trackColor;
  final Color rimColor;
  final Color surfaceColor;
  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final outerR = math.min(size.width, size.height) / 2;
    if (outerR <= 1.0) return;

    final ringR = math.max(1.0, outerR - strokeWidth / 2 - 1.0);
    final discR = ringR + strokeWidth / 2;
    final rect = Rect.fromCircle(center: center, radius: ringR);

    // 1. Subtle translucent frosted well behind the ring.
    if (surfaceColor.a > 0) {
      final wellPaint = Paint()
        ..color = surfaceColor
        ..style = PaintingStyle.fill;
      canvas.drawCircle(center, discR, wellPaint);
    }

    // 2. Delicate vertical specular crystal bezel hairline (no diagonal slash).
    if (rimColor.a > 0) {
      final rimR = discR + 0.35;
      final rimRect = Rect.fromCircle(center: center, radius: rimR);
      final rimPaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.65
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            rimColor,
            rimColor.withValues(alpha: rimColor.a * 0.22),
          ],
        ).createShader(rimRect);
      canvas.drawCircle(center, rimR, rimPaint);
    }

    // 3. Soft translucent ring track.
    final trackPaint = Paint()
      ..color = trackColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth;
    canvas.drawCircle(center, ringR, trackPaint);

    // 4. Rounded-cap determinate progress arc with quiet luminous meniscus.
    final clamped = value.clamp(0.0, 1.0);
    if (clamped <= 0.001) return;

    final sweep = math.min(2 * math.pi, 2 * math.pi * clamped);

    final haloPaint = Paint()
      ..color = arcColor.withValues(alpha: arcColor.a * 0.16)
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth + 1.6
      ..strokeCap = StrokeCap.round;

    if (clamped >= 0.999) {
      canvas.drawCircle(center, ringR, haloPaint);
      final fullPaint = Paint()
        ..color = arcColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth;
      canvas.drawCircle(center, ringR, fullPaint);
      return;
    }

    const startAngle = -math.pi / 2;
    canvas.drawArc(rect, startAngle, sweep, false, haloPaint);

    final arcPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round;
    if (sweep > 0.08) {
      final tailColor = arcColor.withValues(alpha: arcColor.a * 0.84);
      final tipColor = Color.lerp(
        arcColor,
        Colors.white,
        isDark ? 0.16 : 0.08,
      )!;
      arcPaint.shader = SweepGradient(
        startAngle: 0.0,
        endAngle: sweep,
        colors: [tailColor, arcColor, tipColor],
        stops: const [0.0, 0.70, 1.0],
        transform: const GradientRotation(startAngle),
      ).createShader(rect);
    } else {
      arcPaint.color = arcColor;
    }
    canvas.drawArc(rect, startAngle, sweep, false, arcPaint);
  }

  @override
  bool shouldRepaint(covariant _GrassBagGlassProgressRingPainter old) =>
      old.value != value ||
      old.strokeWidth != strokeWidth ||
      old.arcColor != arcColor ||
      old.trackColor != trackColor ||
      old.rimColor != rimColor ||
      old.surfaceColor != surfaceColor ||
      old.isDark != isDark;
}
