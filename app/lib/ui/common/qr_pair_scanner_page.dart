import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart'
    show GlassAccessibilityData;
import 'package:mobile_scanner/mobile_scanner.dart';

import '../../services/native_bridge.dart';
import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/ui_adapter.dart';
import 'qr_temp_file_stub.dart' if (dart.library.io) 'qr_temp_file_io.dart';

/// Maximum image payload size (20 MiB) accepted for gallery/clipboard QR
/// decoding to avoid excessive memory allocation and temp storage usage.
const int kMaxQrImageBytes = 20 * 1024 * 1024;

/// Validation outcome for a QR image buffer prior to decoding.
enum QrImageValidationResult {
  ok,
  empty,
  tooLarge,
}

/// Pure size guard for gallery/clipboard QR image payloads.
QrImageValidationResult validateQrImageByteLength(
  int byteLength, {
  int maxBytes = kMaxQrImageBytes,
}) {
  if (byteLength <= 0) return QrImageValidationResult.empty;
  if (byteLength > maxBytes) return QrImageValidationResult.tooLarge;
  return QrImageValidationResult.ok;
}

/// Serializes camera lifecycle transitions (`start`, `stop`, `restart`,
/// `runCameraTask`, `dispose`) behind a single async queue and enforces a
/// permanent disposed terminal state.
///
/// Guarantees:
/// - `dispose()` is idempotent, drains any in-flight camera task first, and
///   always invokes `stop()` before `dispose()`.
/// - No `start()` / `restart()` / `runCameraTask()` executes once `dispose()`
///   has been requested.
@visibleForTesting
class QrScannerLifecycleCoordinator {
  QrScannerLifecycleCoordinator({
    required Future<void> Function() onStart,
    required Future<void> Function() onStop,
    required Future<void> Function() onDispose,
  })  : _onStart = onStart,
        _onStop = onStop,
        _onDispose = onDispose;

  final Future<void> Function() _onStart;
  final Future<void> Function() _onStop;
  final Future<void> Function() _onDispose;

  bool _disposed = false;
  Future<void> _queue = Future<void>.value();
  Future<void>? _disposeFuture;

  bool get isDisposed => _disposed;

  Future<T?> _enqueue<T>(Future<T?> Function() action) {
    final completer = Completer<T?>();
    _queue = _queue.then((_) async {
      try {
        final result = await action();
        completer.complete(result);
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  Future<bool> start({
    bool Function()? canStart,
    bool rethrowErrors = false,
  }) async {
    if (_disposed) return false;
    final started = await _enqueue<bool>(() async {
      if (_disposed) return false;
      if (canStart != null && !canStart()) return false;
      try {
        await _onStart();
        return true;
      } catch (_) {
        if (rethrowErrors) rethrow;
        return false;
      }
    });
    return started ?? false;
  }

  Future<void> stop() async {
    if (_disposed) return;
    await _enqueue<void>(() async {
      if (_disposed) return;
      try {
        await _onStop();
      } catch (_) {}
    });
  }

  Future<bool> restart({
    bool Function()? canStart,
    bool rethrowStartErrors = false,
  }) async {
    if (_disposed) return false;
    final started = await _enqueue<bool>(() async {
      if (_disposed) return false;
      try {
        await _onStop();
      } catch (_) {}
      if (_disposed) return false;
      if (canStart != null && !canStart()) return false;
      try {
        await _onStart();
        return true;
      } catch (_) {
        if (rethrowStartErrors) rethrow;
        return false;
      }
    });
    return started ?? false;
  }

  Future<T?> runCameraTask<T>(Future<T?> Function() task) async {
    if (_disposed) return null;
    return _enqueue<T>(() async {
      if (_disposed) return null;
      return await task();
    });
  }

  Future<void> dispose() {
    if (_disposeFuture != null) return _disposeFuture!;
    _disposed = true;
    _disposeFuture = _enqueue<void>(() async {
      try {
        await _onStop();
      } catch (_) {}
      try {
        await _onDispose();
      } catch (_) {}
    });
    return _disposeFuture!;
  }
}

/// Full-screen Liquid Glass QR code scanner for instant 1-scan GrassBag pairing with
/// `dsh-gbridge` Desktop/Web QR codes (`grassbag://pair?...` or `http://<ip>:<port>/?token=...`).
class QrPairScannerPage extends ConsumerStatefulWidget {
  const QrPairScannerPage({super.key});

  @override
  ConsumerState<QrPairScannerPage> createState() => _QrPairScannerPageState();
}

class _QrPairScannerPageState extends ConsumerState<QrPairScannerPage>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final MobileScannerController _scannerCtrl;
  late final QrScannerLifecycleCoordinator _cameraLifecycle;
  late final AnimationController _beamCtrl;
  bool _disposed = false;
  bool _handled = false;
  bool _analyzingImage = false;
  bool _readingClipboard = false;
  bool _lifecycleResumed = true;
  bool _cameraHasError = false;
  bool _reduceMotion = false;
  GrassBagAccent? _cachedAccent;
  bool? _cachedHighContrast;
  GrassBagTokens? _cachedDarkTokens;
  ThemeData? _cachedDarkTheme;
  String? _hintMessage;
  Timer? _hintTimer;

  bool _canStartCamera() =>
      mounted && !_disposed && !_handled && !_analyzingImage && _lifecycleResumed;

  void _syncBeamTicker() {
    if (_disposed) return;
    final shouldRun = _lifecycleResumed &&
        !_handled &&
        !_analyzingImage &&
        !_cameraHasError &&
        !_reduceMotion;
    if (shouldRun) {
      if (!_beamCtrl.isAnimating) {
        _beamCtrl.repeat(reverse: true);
      }
    } else if (_beamCtrl.isAnimating) {
      _beamCtrl.stop();
    }
  }

  void _onScannerStateChanged() {
    if (_disposed || !mounted) return;
    final err = _scannerCtrl.value.error != null;
    if (err != _cameraHasError) {
      _cameraHasError = err;
      _syncBeamTicker();
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _scannerCtrl = MobileScannerController(
      detectionSpeed: DetectionSpeed.noDuplicates,
      formats: const [BarcodeFormat.qrCode],
      facing: GrassBagAppleNativeUi.isMacOs ? CameraFacing.front : CameraFacing.back,
    )..addListener(_onScannerStateChanged);
    _cameraLifecycle = QrScannerLifecycleCoordinator(
      onStart: _scannerCtrl.start,
      onStop: _scannerCtrl.stop,
      onDispose: _scannerCtrl.dispose,
    );
    _beamCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2200),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextReduce = GrassBagMotion.reduceMotion(context);
    if (_reduceMotion != nextReduce) {
      _reduceMotion = nextReduce;
    }
    _syncBeamTicker();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_disposed) return;
    _lifecycleResumed = state == AppLifecycleState.resumed;
    _syncBeamTicker();
    if (!mounted || _handled) return;
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      unawaited(_cameraLifecycle.stop());
    } else if (state == AppLifecycleState.resumed && !_analyzingImage) {
      if (_cameraHasError) {
        unawaited(_cameraLifecycle.restart(canStart: _canStartCamera));
      } else {
        unawaited(_cameraLifecycle.start(canStart: _canStartCamera));
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    _hintTimer?.cancel();
    _hintTimer = null;
    _scannerCtrl.removeListener(_onScannerStateChanged);
    _beamCtrl.dispose();
    unawaited(_cameraLifecycle.dispose());
    super.dispose();
  }

  void _showInlineHint(String msg) {
    _hintTimer?.cancel();
    if (!mounted) return;
    setState(() => _hintMessage = msg);
    _hintTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => _hintMessage = null);
    });
  }

  void _handleDecodedBarcodes(List<Barcode> barcodes) {
    if (_disposed || _handled || !mounted) return;
    for (final code in barcodes) {
      final raw = code.rawValue?.trim() ?? '';
      if (raw.isEmpty) continue;
      final parsed = parseRemoteHostInput(raw, strictQr: true);
      if (parsed != null) {
        _handled = true;
        _syncBeamTicker();
        GrassBagHaptics.confirm();
        Navigator.of(context).pop<String>(raw);
        return;
      }
      _showInlineHint('未识别到配对链接，请对准「手机连接」二维码');
    }
  }

  Future<void> _toggleTorch() async {
    if (_disposed || !mounted) return;
    try {
      await _cameraLifecycle.runCameraTask(() => _scannerCtrl.toggleTorch());
    } catch (_) {
      if (mounted && !_disposed) {
        _showInlineHint('当前设备不支持切换闪光灯');
      }
    }
  }

  Future<void> _scanFromGallery() async {
    if (_disposed || _analyzingImage || _handled) return;
    setState(() => _analyzingImage = true);
    _syncBeamTicker();
    String? tempPath;
    try {
      final picked = await GrassBagNativeBridge.instance.pickAttachment(mime: 'image/*');
      if (_disposed || !mounted) return;
      if (picked == null) {
        return;
      }
      if (picked.error != null && picked.error!.trim().isNotEmpty) {
        _showInlineHint(picked.error!.trim());
        return;
      }
      final sizeCheck = validateQrImageByteLength(picked.bytes.length);
      if (sizeCheck == QrImageValidationResult.empty) {
        _showInlineHint('所选图片为空或无法读取');
        return;
      }
      if (sizeCheck == QrImageValidationResult.tooLarge) {
        _showInlineHint('所选图片过大（超过 20 MB），请选择更小的二维码截图');
        return;
      }
      if (GrassBagAppleNativeUi.isApplePlatform) {
        final visionPayload =
            await GrassBagNativeBridge.instance.decodeQrImageBytes(picked.bytes);
        if (_disposed || !mounted) return;
        if (visionPayload != null && visionPayload.isNotEmpty) {
          final parsed = parseRemoteHostInput(visionPayload, strictQr: true) ??
              parseRemoteHostInput(visionPayload);
          if (parsed != null) {
            _handled = true;
            _syncBeamTicker();
            GrassBagHaptics.confirm();
            Navigator.of(context).pop<String>(visionPayload);
            return;
          }
          _showInlineHint('未识别到配对链接，请选择「手机连接」二维码图片');
          return;
        }
      }
      if (_disposed || !mounted) return;
      tempPath = await writeTempQrImageFile(picked.bytes, picked.name);
      if (_disposed || !mounted) return;
      if (tempPath == null) {
        _showInlineHint('无法读取所选图片');
        return;
      }
      final pathToAnalyze = tempPath;
      final capture = await _cameraLifecycle.runCameraTask(
        () => _scannerCtrl.analyzeImage(pathToAnalyze),
      );
      if (_disposed || !mounted) return;
      if (capture == null || capture.barcodes.isEmpty) {
        _showInlineHint('所选图片中未检测到有效二维码');
        return;
      }
      _handleDecodedBarcodes(capture.barcodes);
    } catch (_) {
      if (mounted && !_disposed) {
        _showInlineHint('识别相册图片失败，请尝试直接扫码或粘贴链接');
      }
    } finally {
      final pathToDelete = tempPath;
      tempPath = null;
      if (pathToDelete != null) {
        try {
          await deleteTempQrImageFile(pathToDelete);
        } catch (_) {}
      }
      if (mounted && !_disposed) {
        setState(() => _analyzingImage = false);
        _syncBeamTicker();
        if (!_handled && _lifecycleResumed && !_cameraHasError) {
          unawaited(
            _cameraLifecycle.start(
              canStart: () => _canStartCamera() && !_cameraHasError,
            ),
          );
        }
      }
    }
  }

  Future<void> _useClipboardFallback() async {
    if (_disposed || _handled || _readingClipboard) return;
    _readingClipboard = true;
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      if (_disposed || !mounted || _handled) return;
      final text = data?.text?.trim() ?? '';
      if (text.isNotEmpty && parseRemoteHostInput(text) != null) {
        _handled = true;
        GrassBagHaptics.selection();
        Navigator.of(context).pop<String>(text);
        return;
      }
      // Also support pasting a copied QR code screenshot directly from clipboard!
      final clipImg = await GrassBagNativeBridge.instance.readClipboardBinaryItem();
      if (_disposed || !mounted || _handled) return;
      if (clipImg != null && clipImg.bytes.isNotEmpty) {
        if (validateQrImageByteLength(clipImg.bytes.length) ==
            QrImageValidationResult.tooLarge) {
          _showInlineHint('剪贴板图片过大（超过 20 MB），请改用配对链接或较小截图');
          return;
        }
        final qrFromClip =
            await GrassBagNativeBridge.instance.decodeQrImageBytes(clipImg.bytes);
        if (_disposed || !mounted || _handled) return;
        if (qrFromClip != null && parseRemoteHostInput(qrFromClip) != null) {
          _handled = true;
          GrassBagHaptics.confirm();
          Navigator.of(context).pop<String>(qrFromClip);
          return;
        }
      }
      if (text.isEmpty) {
        _showInlineHint('剪贴板为空，请先复制配对链接');
      } else {
        _showInlineHint('剪贴板内容不是有效的配对链接');
      }
    } finally {
      _readingClipboard = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final slice = ref.watch(
      appProvider.select((s) => (tier: s.glassTier, accent: s.accent)),
    );
    final tier = slice.tier;
    final effectiveTier = resolveEffectiveGlassTier(context, tier);
    final highContrast = MediaQuery.highContrastOf(context);
    final reduceTransparency =
        GlassAccessibilityData.of(context).reduceTransparency ||
            effectiveTier == GrassBagGlassTier.solid ||
            highContrast;
    final opticalStrength = GrassBagGlassTierScope.opticalStrengthOf(context);
    if (_cachedAccent != slice.accent ||
        _cachedHighContrast != highContrast ||
        _cachedDarkTheme == null) {
      _cachedAccent = slice.accent;
      _cachedHighContrast = highContrast;
      _cachedDarkTokens = GrassBagTokens.resolve(
        slice.accent,
        Brightness.dark,
        highContrast: highContrast,
      );
      _cachedDarkTheme = _cachedDarkTokens!.toMaterialTheme();
    }
    final darkTokens = _cachedDarkTokens!;
    final darkTheme = _cachedDarkTheme!;
    final hudMaterial = _ScannerHudMaterial(
      effectiveTier: effectiveTier,
      highContrast: highContrast,
      reduceTransparency: reduceTransparency,
      darkTokens: darkTokens,
    );
    final screenSize = MediaQuery.sizeOf(context);
    final pad = MediaQuery.paddingOf(context);
    final availH = (screenSize.height - pad.vertical - 260.0).clamp(160.0, 290.0);
    final boxEdge = math.min(screenSize.width * 0.68, availH).clamp(160.0, 290.0);
    final supportsGallery = !kIsWeb && GrassBagNativeBridge.instance.hasNativeChannel;

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: const SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: Brightness.light,
        statusBarBrightness: Brightness.dark,
        systemNavigationBarColor: Colors.transparent,
        systemNavigationBarDividerColor: Colors.transparent,
        systemNavigationBarIconBrightness: Brightness.light,
        systemNavigationBarContrastEnforced: false,
      ),
      child: Theme(
        data: darkTheme,
        child: GrassBagGlassTierScope(
          tier: effectiveTier,
          opticalStrength: opticalStrength,
          child: Scaffold(
          backgroundColor: Colors.black,
          body: ValueListenableBuilder<MobileScannerState>(
            valueListenable: _scannerCtrl,
            builder: (context, scannerState, _) {
              final hasCameraError = scannerState.error != null;
              final torchOn = scannerState.torchState == TorchState.on;
              final torchAvailable = scannerState.torchState != TorchState.unavailable;
              return Stack(
                fit: StackFit.expand,
                children: [
                  // Live camera feed
                  MobileScanner(
                    controller: _scannerCtrl,
                    onDetect: (capture) => _handleDecodedBarcodes(capture.barcodes),
                    errorBuilder: (ctx, err) {
                      final isDenied = err.errorCode == MobileScannerErrorCode.permissionDenied;
                      return Center(
                        child: SingleChildScrollView(
                          physics: const BouncingScrollPhysics(),
                          padding: EdgeInsets.fromLTRB(
                            24,
                            pad.top + 68,
                            24,
                            pad.bottom + 150,
                          ),
                          child: _ScannerHudSurface(
                            surfaceKey: const ValueKey('qr-scanner-error-card'),
                            backdropKey: const ValueKey('qr-scanner-error-backdrop'),
                            material: hudMaterial,
                            darkTokens: darkTokens,
                            borderRadius: 24,
                            tintColor: hudMaterial.errorCardTint,
                            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 22),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                GrassBagSquircleIcon(
                                  icon: CupertinoIcons.camera_fill,
                                  color: darkTokens.primaryHi,
                                  size: 48,
                                  iconSize: 22,
                                ),
                                const SizedBox(height: 12),
                                Text(
                                  isDenied ? '未获得相机权限' : '无法启动相机预览',
                                  style: const TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.w600,
                                    color: Colors.white,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  isDenied
                                      ? (supportsGallery
                                          ? '请授予相机权限，或从相册选图 / 粘贴链接。'
                                          : '请在系统设置开启相机权限，或粘贴配对链接。')
                                      : (supportsGallery
                                          ? '相机暂不可用，可从相册选图或粘贴链接。'
                                          : '相机暂不可用，可粘贴配对链接。'),
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    height: 1.45,
                                    color: Colors.white.withValues(alpha: 0.78),
                                  ),
                                ),
                                const SizedBox(height: 14),
                                Wrap(
                                  spacing: 10,
                                  runSpacing: 10,
                                  alignment: WrapAlignment.center,
                                  children: [
                                    if (isDenied && supportsGallery)
                                      SizedBox(
                                        width: 158,
                                        child: GrassBagPrimaryGlassButton(
                                          label: '去开启相机权限',
                                          icon: CupertinoIcons.settings,
                                          height: 38,
                                          tier: effectiveTier,
                                          insideGlass: true,
                                          onTap: () => GrassBagNativeBridge.instance
                                              .openPermissionSettings('camera'),
                                        ),
                                      ),
                                    SizedBox(
                                      width: 144,
                                      child: GrassBagSecondaryGlassButton(
                                        label: '重试启动相机',
                                        icon: CupertinoIcons.refresh,
                                        height: 38,
                                        tier: effectiveTier,
                                        insideGlass: true,
                                        onTap: () => unawaited(() async {
                                          try {
                                            final started = await _cameraLifecycle.restart(
                                              canStart: () =>
                                                  mounted &&
                                                  !_disposed &&
                                                  !_handled &&
                                                  !_analyzingImage,
                                              rethrowStartErrors: true,
                                            );
                                            if (!started &&
                                                mounted &&
                                                !_disposed &&
                                                !_handled &&
                                                !_analyzingImage) {
                                              _showInlineHint('相机启动失败，请检查权限或使用相册/粘贴');
                                            }
                                          } catch (_) {
                                            if (mounted && !_disposed) {
                                              _showInlineHint('相机启动失败，请检查权限或使用相册/粘贴');
                                            }
                                          }
                                        }()),
                                      ),
                                    ),
                                    SizedBox(
                                      width: 158,
                                      child: GrassBagSecondaryGlassButton(
                                        label: '改用粘贴连接链接',
                                        icon: CupertinoIcons.doc_on_clipboard,
                                        height: 38,
                                        tier: effectiveTier,
                                        insideGlass: true,
                                        accentForeground: true,
                                        onTap: _useClipboardFallback,
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),

                  // Translucent framing overlay + rounded glass viewfinder cutout (lifted cleanly
                  // above bottom HUD so compact screens never collide with corner brackets!)
                  if (!hasCameraError)
                    RepaintBoundary(
                      child: IgnorePointer(
                        child: CustomPaint(
                          painter: _ScannerCutoutPainter(
                            boxEdge: boxEdge,
                            accent: darkTokens.primary,
                            centerYOffset: -26.0,
                          ),
                        ),
                      ),
                    ),

                  // Animated luminous scan beam inside the viewfinder square (hidden under Reduce Motion):
                  if (!hasCameraError && !_reduceMotion)
                    Center(
                      child: Transform.translate(
                        offset: const Offset(0, -26.0),
                        child: RepaintBoundary(
                          child: SizedBox(
                            width: boxEdge - 24,
                            height: boxEdge - 24,
                            child: AnimatedBuilder(
                              animation: _beamCtrl,
                              child: Align(
                                alignment: Alignment.topCenter,
                                child: Container(
                                  height: 2.5,
                                  decoration: BoxDecoration(
                                    borderRadius: BorderRadius.circular(999),
                                    gradient: LinearGradient(
                                      colors: [
                                        darkTokens.primary.withValues(alpha: 0.0),
                                        darkTokens.primary.withValues(alpha: 0.92),
                                        Colors.white.withValues(alpha: 0.95),
                                        darkTokens.primary.withValues(alpha: 0.92),
                                        darkTokens.primary.withValues(alpha: 0.0),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                              builder: (_, beamChild) {
                                final travel = math.max(0.0, (boxEdge - 24.0) * 0.88 - 2.5);
                                final topMargin = (boxEdge - 24.0) * 0.06;
                                return Transform.translate(
                                  offset: Offset(0, topMargin + _beamCtrl.value * travel),
                                  child: beamChild,
                                );
                              },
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
                  // Top floating Liquid Glass bar (harmonized 3-tier dark optical glass across all 3 HUD pills)
                  Positioned(
                    top: GbViewportMetrics.of(context).headerTopOffset,
                    left: 16,
                    right: 16,
                    child: Row(
                      children: [
                        _ScannerHudCircleButton(
                          surfaceKey: const ValueKey('qr-scanner-back-btn'),
                          backdropKey: const ValueKey('qr-scanner-back-backdrop'),
                          material: hudMaterial,
                          darkTokens: darkTokens,
                          icon: CupertinoIcons.chevron_left,
                          tooltip: '返回',
                          size: 44,
                          iconSize: 19,
                          iconColor: Colors.white,
                          tintColor: hudMaterial.topPillTint,
                          onTap: () => Navigator.of(context).pop(),
                        ),
                        const Spacer(),
                        _ScannerHudSurface(
                          surfaceKey: const ValueKey('qr-scanner-title-pill'),
                          backdropKey: const ValueKey('qr-scanner-title-backdrop'),
                          material: hudMaterial,
                          darkTokens: darkTokens,
                          borderRadius: 999,
                          isPill: true,
                          height: 44,
                          tintColor: hudMaterial.topPillTint,
                          padding: const EdgeInsets.symmetric(horizontal: 15),
                          alignment: Alignment.center,
                          child: const Text(
                            '扫码连接电脑',
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                              color: Colors.white,
                            ),
                          ),
                        ),
                        const Spacer(),
                        if (torchAvailable && !hasCameraError)
                          _ScannerHudCircleButton(
                            surfaceKey: const ValueKey('qr-scanner-torch-btn'),
                            backdropKey: const ValueKey('qr-scanner-torch-backdrop'),
                            material: hudMaterial,
                            darkTokens: darkTokens,
                            icon: torchOn ? CupertinoIcons.bolt_fill : CupertinoIcons.bolt,
                            tooltip: torchOn ? '关闭闪光灯' : '开启闪光灯',
                            size: 44,
                            iconSize: 18,
                            iconColor: torchOn ? darkTokens.warn : Colors.white,
                            tintColor: torchOn
                                ? hudMaterial.torchActiveTint(darkTokens)
                                : hudMaterial.topPillTint,
                            onTap: _toggleTorch,
                          )
                        else
                          const SizedBox(width: 44, height: 44),
                      ],
                    ),
                  ),

                  // Bottom stack: inline feedback pill + floating Liquid Glass actions card
                  Positioned(
                    left: 16,
                    right: 16,
                    bottom: pad.bottom + 18,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        AnimatedSwitcher(
                          duration: GrassBagMotion.duration(
                            context,
                            const Duration(milliseconds: 200),
                          ),
                          switchInCurve: Curves.easeOutCubic,
                          switchOutCurve: Curves.easeInCubic,
                          child: _hintMessage != null
                              ? Padding(
                                  key: ValueKey(_hintMessage),
                                  padding: const EdgeInsets.only(bottom: 10),
                                  child: Center(
                                    child: _ScannerHudSurface(
                                      surfaceKey: const ValueKey('qr-scanner-hint-pill'),
                                      backdropKey: const ValueKey('qr-scanner-hint-backdrop'),
                                      material: hudMaterial,
                                      darkTokens: darkTokens,
                                      borderRadius: 14,
                                      tintColor: hudMaterial.toastTint,
                                      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 8),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Icon(
                                            CupertinoIcons.info_circle_fill,
                                            size: 14,
                                            color: darkTokens.primaryHi,
                                          ),
                                          const SizedBox(width: 6),
                                          Flexible(
                                            child: Text(
                                              _hintMessage!,
                                              textAlign: TextAlign.center,
                                              style: const TextStyle(
                                                fontSize: 12.5,
                                                color: Colors.white,
                                                height: 1.35,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                )
                              : const SizedBox.shrink(),
                        ),
                        _ScannerHudSurface(
                          surfaceKey: const ValueKey('qr-scanner-action-dock'),
                          backdropKey: const ValueKey('qr-scanner-dock-backdrop'),
                          material: hudMaterial,
                          darkTokens: darkTokens,
                          borderRadius: 24,
                          padding: const EdgeInsets.all(14),
                          tintColor: hudMaterial.dockTint,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                hasCameraError
                                    ? (supportsGallery
                                        ? '相机不可用，可从相册选图或粘贴链接'
                                        : '相机不可用，可直接粘贴配对链接')
                                    : '对准电脑端「手机连接」二维码',
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  height: 1.45,
                                  fontWeight: FontWeight.w500,
                                  color: Colors.white.withValues(alpha: 0.90),
                                ),
                              ),
                              const SizedBox(height: 11),
                              Row(
                                children: [
                                  if (supportsGallery) ...[
                                    Expanded(
                                      child: GrassBagSecondaryGlassButton(
                                        label: _analyzingImage ? '识别中…' : '相册选图',
                                        icon: CupertinoIcons.photo,
                                        height: 44,
                                        tier: effectiveTier,
                                        insideGlass: true,
                                        onTap: _analyzingImage ? null : _scanFromGallery,
                                      ),
                                    ),
                                    const SizedBox(width: 10),
                                  ],
                                  Expanded(
                                    child: GrassBagPrimaryGlassButton(
                                      label: '粘贴配对链接',
                                      icon: CupertinoIcons.doc_on_clipboard,
                                      height: 44,
                                      tier: effectiveTier,
                                      insideGlass: true,
                                      onTap: _useClipboardFallback,
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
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
      ),
    );
  }
}

@immutable
class _ScannerHudMaterial {
  const _ScannerHudMaterial({
    required this.effectiveTier,
    required this.highContrast,
    required this.reduceTransparency,
    required this.darkTokens,
  });

  final GrassBagGlassTier effectiveTier;
  final bool highContrast;
  final bool reduceTransparency;
  final GrassBagTokens darkTokens;

  bool get useLiveBackdrop => !reduceTransparency;

  bool get isFrosted =>
      useLiveBackdrop && effectiveTier == GrassBagGlassTier.frosted;

  double get blurSigma => isFrosted ? 22.0 : 18.0;

  Color get _baseObsidian =>
      Color.lerp(darkTokens.cardSolid, Colors.black, 0.35)!;

  Color get _solidBase =>
      Color.lerp(darkTokens.cardSolid, Colors.black, 0.22)!;

  double get _solidAlpha => highContrast ? 0.96 : 0.92;

  BorderSide get solidBorderSide => BorderSide(
        color: Colors.white.withValues(alpha: highContrast ? 0.62 : 0.42),
        width: 1.0,
      );

  Color get topPillTint => !useLiveBackdrop
      ? _solidBase.withValues(alpha: _solidAlpha)
      : _baseObsidian.withValues(alpha: isFrosted ? 0.56 : 0.30);

  Color torchActiveTint(GrassBagTokens tokens) => !useLiveBackdrop
      ? Color.lerp(_solidBase, tokens.warn, 0.28)!
          .withValues(alpha: _solidAlpha)
      : darkTokens.warn.withValues(alpha: 0.22);

  Color get dockTint => !useLiveBackdrop
      ? _solidBase.withValues(alpha: _solidAlpha)
      : _baseObsidian.withValues(alpha: isFrosted ? 0.60 : 0.34);

  Color get toastTint => !useLiveBackdrop
      ? _solidBase.withValues(alpha: highContrast ? 0.96 : 0.94)
      : _baseObsidian.withValues(alpha: isFrosted ? 0.68 : 0.44);

  Color get errorCardTint => !useLiveBackdrop
      ? _solidBase.withValues(alpha: _solidAlpha)
      : (isFrosted
          ? _baseObsidian.withValues(alpha: 0.64)
          : Color.lerp(darkTokens.cardSolid, Colors.white, 0.05)!
              .withValues(alpha: 0.36));
}

class _ScannerHudSurface extends StatelessWidget {
  const _ScannerHudSurface({
    this.surfaceKey,
    this.backdropKey,
    required this.material,
    required this.darkTokens,
    required this.borderRadius,
    required this.tintColor,
    required this.child,
    this.isPill = false,
    this.height,
    this.padding,
    this.alignment,
  });

  final Key? surfaceKey;
  final Key? backdropKey;
  final _ScannerHudMaterial material;
  final GrassBagTokens darkTokens;
  final double borderRadius;
  final Color tintColor;
  final Widget child;
  final bool isPill;
  final double? height;
  final EdgeInsetsGeometry? padding;
  final AlignmentGeometry? alignment;

  @override
  Widget build(BuildContext context) {
    final scopedChild = KyantGlassAncestorScope(child: child);
    if (!material.useLiveBackdrop) {
      final shape = isPill
          ? StadiumBorder(side: material.solidBorderSide)
          : RoundedSuperellipseBorder(
              borderRadius: BorderRadius.circular(borderRadius),
              side: material.solidBorderSide,
            );
      final inner = Container(
        height: height,
        padding: padding,
        alignment: alignment,
        child: scopedChild,
      );
      return DecoratedBox(
        key: surfaceKey,
        decoration: ShapeDecoration(
          color: tintColor,
          shape: shape,
        ),
        child: isPill
            ? ClipRRect(
                borderRadius: BorderRadius.circular(999),
                child: inner,
              )
            : ClipRSuperellipse(
                borderRadius: BorderRadius.circular(borderRadius),
                child: inner,
              ),
      );
    }

    final glassBody = BackdropFilter(
      key: backdropKey,
      filter: ui.ImageFilter.blur(
        sigmaX: material.blurSigma,
        sigmaY: material.blurSigma,
        tileMode: ui.TileMode.clamp,
      ),
      child: GrassBagFresnelGlassSurface(
        key: surfaceKey,
        borderRadius: borderRadius,
        isPill: isPill,
        elevated: false,
        paintTopSheen: false,
        tintColor: tintColor,
        height: height,
        padding: padding,
        alignment: alignment,
        child: scopedChild,
      ),
    );
    return isPill
        ? ClipRRect(
            borderRadius: BorderRadius.circular(999),
            child: glassBody,
          )
        : ClipRSuperellipse(
            borderRadius: BorderRadius.circular(borderRadius),
            child: glassBody,
          );
  }
}

class _ScannerHudCircleButton extends StatelessWidget {
  const _ScannerHudCircleButton({
    this.surfaceKey,
    this.backdropKey,
    required this.material,
    required this.darkTokens,
    required this.icon,
    required this.tooltip,
    required this.iconColor,
    required this.tintColor,
    required this.onTap,
    this.size = 44,
    this.iconSize = 19,
  });

  final Key? surfaceKey;
  final Key? backdropKey;
  final _ScannerHudMaterial material;
  final GrassBagTokens darkTokens;
  final IconData icon;
  final String tooltip;
  final Color iconColor;
  final Color tintColor;
  final VoidCallback onTap;
  final double size;
  final double iconSize;

  @override
  Widget build(BuildContext context) {
    if (!material.useLiveBackdrop) {
      final btn = Semantics(
        button: true,
        label: tooltip,
        child: GrassBagSpringTap(
          onTap: () {
            GrassBagHaptics.selection();
            onTap();
          },
          pressedScale: 0.94,
          isCircle: true,
          child: Container(
            key: surfaceKey,
            width: size,
            height: size,
            decoration: ShapeDecoration(
              color: tintColor,
              shape: CircleBorder(side: material.solidBorderSide),
            ),
            child: Center(
              child: Icon(icon, size: iconSize, color: iconColor),
            ),
          ),
        ),
      );
      return Tooltip(message: tooltip, excludeFromSemantics: true, child: btn);
    }

    return ClipOval(
      child: BackdropFilter(
        key: backdropKey,
        filter: ui.ImageFilter.blur(
          sigmaX: material.blurSigma,
          sigmaY: material.blurSigma,
          tileMode: ui.TileMode.clamp,
        ),
        child: CustomPaint(
          foregroundPainter: GrassBagFresnelRimPainter(
            isDark: true,
            isCircle: true,
            accent: darkTokens.primaryHi,
            tinted: true,
            frosted: material.isFrosted,
            paintTopSheen: false,
          ),
          child: KyantGlassAncestorScope(
            child: GrassBagGlassCircleButton(
              key: surfaceKey,
              icon: icon,
              tooltip: tooltip,
              tier: material.effectiveTier,
              size: size,
              iconSize: iconSize,
              iconColor: iconColor,
              tintColor: tintColor,
              platformViewBackdrop: true,
              onTap: onTap,
            ),
          ),
        ),
      ),
    );
  }
}

class _ScannerCutoutPainter extends CustomPainter {
  const _ScannerCutoutPainter({
    required this.boxEdge,
    required this.accent,
    this.centerYOffset = 0.0,
  });

  final double boxEdge;
  final Color accent;
  final double centerYOffset;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Rect.fromCenter(
      center: Offset(size.width / 2, size.height / 2 + centerYOffset),
      width: boxEdge,
      height: boxEdge,
    );
    const cornerR = 26.0;
    final rrect = RRect.fromRectAndRadius(rect, const Radius.circular(cornerR));
    final scrimPath = Path()
      ..addRect(Offset.zero & size)
      ..addRRect(rrect)
      ..fillType = PathFillType.evenOdd;
    canvas.drawPath(
      scrimPath,
      Paint()..color = Colors.black.withValues(alpha: 0.56),
    );

    // Uniform translucent neutral hairline rim so the circular-arc brackets stay prominent
    canvas.drawRRect(
      rrect,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.8
        ..color = Colors.white.withValues(alpha: 0.24),
    );

    // Crisp luminous circular-arc corner brackets matching the exact 26pt cutout radius
    const cornerLen = 34.0;
    final bracketPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.4
      ..strokeCap = StrokeCap.round
      ..color = accent;

    void drawCorner(Offset origin, double dx, double dy, bool clockwise) {
      final path = Path()
        ..moveTo(origin.dx, origin.dy + dy * cornerLen)
        ..lineTo(origin.dx, origin.dy + dy * cornerR)
        ..arcToPoint(
          Offset(origin.dx + dx * cornerR, origin.dy),
          radius: const Radius.circular(cornerR),
          clockwise: clockwise,
        )
        ..lineTo(origin.dx + dx * cornerLen, origin.dy);
      canvas.drawPath(path, bracketPaint);
    }

    drawCorner(rect.topLeft, 1, 1, true);
    drawCorner(rect.topRight, -1, 1, false);
    drawCorner(rect.bottomLeft, 1, -1, false);
    drawCorner(rect.bottomRight, -1, -1, true);
  }

  @override
  bool shouldRepaint(covariant _ScannerCutoutPainter oldDelegate) =>
      oldDelegate.boxEdge != boxEdge ||
      oldDelegate.accent != accent ||
      oldDelegate.centerYOffset != centerYOffset;
}
