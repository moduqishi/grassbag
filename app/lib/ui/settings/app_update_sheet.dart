import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart' show Colors, Divider;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/app_update_service.dart';
import '../../services/native_bridge.dart';
import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_ios27_primitives.dart';
import '../../theme/grassbag_mascot.dart';
import '../../theme/grassbag_theme.dart';
import '../common/grassbag_sheets.dart';
import '../onboarding/onboarding_page.dart';

/// Opens a Liquid Glass bottom sheet displaying the latest GitHub Release details,
/// changelog, download progress, and one-tap Android APK installer.
Future<void> showAppUpdateSheet(BuildContext context, WidgetRef ref) {
  return showGrassBagSheet<void>(
    context,
    title: '应用版本与更新',
    subtitle: '自动测速优选最快镜像 · 失败自动切换备用源',
    icon: CupertinoIcons.arrow_down_circle_fill,
    bodyBuilder: (_) => const _AppUpdateSheetBody(),
  );
}

class _AppUpdateSheetBody extends ConsumerStatefulWidget {
  const _AppUpdateSheetBody();

  @override
  ConsumerState<_AppUpdateSheetBody> createState() => _AppUpdateSheetBodyState();
}

class _AppUpdateSheetBodyState extends ConsumerState<_AppUpdateSheetBody> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final st = ref.read(appProvider);
      final hasLocalApk = st.appUpdateLocalApkPath != null && st.appUpdateLocalApkPath!.isNotEmpty;
      if (st.hasAppUpdate &&
          st.appUpdateInfo?.apkDownloadUrl != null &&
          !st.appUpdateDownloading &&
          !hasLocalApk) {
        unawaited(ref.read(appProvider.notifier).probeAppUpdateMirrors());
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final s = ref.watch(
      appProvider.select(
        (st) => (
          glassTier: st.glassTier,
          appVersion: st.appVersion,
          appBuildNumber: st.appBuildNumber,
          appVersionLabel: st.appVersionLabel,
          appUpdateInfo: st.appUpdateInfo,
          hasAppUpdate: st.hasAppUpdate,
          checkingAppUpdate: st.checkingAppUpdate,
          appUpdateError: st.appUpdateError,
          appUpdateDownloading: st.appUpdateDownloading,
          appUpdateDownloadProgress: st.appUpdateDownloadProgress,
          appUpdateDownloadBytes: st.appUpdateDownloadBytes,
          appUpdateTotalBytes: st.appUpdateTotalBytes,
          appUpdateDownloadSpeedBytesPerSec: st.appUpdateDownloadSpeedBytesPerSec,
          appUpdateDownloadSource: st.appUpdateDownloadSource,
          appUpdateMirrorProbing: st.appUpdateMirrorProbing,
          appUpdateMirrorResults: st.appUpdateMirrorResults,
          appUpdatePreferredMirrorUri: st.appUpdatePreferredMirrorUri,
          appUpdateLocalApkPath: st.appUpdateLocalApkPath,
        ),
      ),
    );
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final release = s.appUpdateInfo;
    final isAndroid = GrassBagNativeBridge.instance.isAndroidNative;
    final hasLocalApk = s.appUpdateLocalApkPath != null && s.appUpdateLocalApkPath!.isNotEmpty;

    final hasErr = s.appUpdateError != null && s.appUpdateError!.isNotEmpty;
    final (statusLabel, statusFg, statusDot) = s.checkingAppUpdate
        ? ('检查中', t.primary, true)
        : s.hasAppUpdate
            ? ('可更新', t.primary, true)
            : hasErr
                ? ('检查失败', t.warn, true)
                : release != null
                    ? ('最新', t.ok, true)
                    : ('待检查', t.text3, false);

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 2),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const _UpdateBrandEmblem(
                size: 46,
                borderRadius: 14,
                compactHalo: true,
              ),
              const SizedBox(height: 4),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    'GrassBag',
                    style: TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.35,
                      color: t.text,
                    ),
                  ),
                  const SizedBox(width: 7),
                  _UpdateStatusPill(
                    label: statusLabel,
                    accent: statusFg,
                    neutral: !statusDot,
                    showDot: statusDot,
                    compact: true,
                  ),
                ],
              ),
              const SizedBox(height: 6),
              if (release != null && s.hasAppUpdate)
                _VersionTransitionPill(
                  key: const ValueKey('update-sheet-version-pill'),
                  fromVersion: s.appVersionLabel,
                  toVersion: release.versionLabel,
                  centered: true,
                  compact: true,
                )
              else
                Text(
                  '当前版本 v${s.appVersionLabel}',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: t.text2,
                  ),
                ),
              if (release != null) ...[
                const SizedBox(height: 4),
                Text(
                  [
                    if (release.publishedAt != null)
                      '发布于 ${_formatDate(release.publishedAt!.toLocal())}',
                    if (release.formattedApkSize.isNotEmpty)
                      'APK ${release.formattedApkSize}',
                  ].join(' · '),
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 11, color: t.text3),
                ),
              ],
            ],
          ),
        ),
        if (s.appUpdateError != null && s.appUpdateError!.isNotEmpty) ...[
          const SizedBox(height: 8),
          GrassBagStatusBanner(
            tone: GrassBagBannerTone.warn,
            message: s.appUpdateError!,
            borderRadius: 14,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          ),
        ],
        if (release != null && release.body.isNotEmpty) ...[
          const SizedBox(height: 8),
          Padding(
            padding: const EdgeInsets.only(left: 4),
            child: Text(
              '更新日志',
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                letterSpacing: -0.1,
                color: t.text3,
              ),
            ),
          ),
          const SizedBox(height: 4),
          GrassBagSheetSection(
            borderRadius: 16,
            padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
            children: [
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 136),
                child: SingleChildScrollView(
                  physics: const BouncingScrollPhysics(),
                  child: _ReleaseNotesBlock(markdown: release.body),
                ),
              ),
            ],
          ),
        ],
        if (release != null &&
            s.hasAppUpdate &&
            release.apkDownloadUrl != null &&
            !hasLocalApk &&
            !kIsWeb) ...[
          const SizedBox(height: 9),
          _MirrorRouteSelectorCard(
            probing: s.appUpdateMirrorProbing,
            results: s.appUpdateMirrorResults,
            preferredUri: s.appUpdatePreferredMirrorUri,
            disabled: s.appUpdateDownloading,
            onRetest: () => unawaited(ctrl.probeAppUpdateMirrors(force: true)),
            onSelectRoute: ctrl.selectAppUpdateMirror,
          ),
        ],
        if (s.appUpdateDownloading) ...[
          const SizedBox(height: 9),
          _DownloadProgressCard(
            progress: s.appUpdateDownloadProgress,
            receivedBytes: s.appUpdateDownloadBytes,
            totalBytes: s.appUpdateTotalBytes,
            speedBytesPerSec: s.appUpdateDownloadSpeedBytesPerSec,
            sourceLabel: s.appUpdateDownloadSource,
            insideSheet: true,
          ),
          const SizedBox(height: 8),
          GrassBagSecondaryGlassButton(
            label: '取消下载',
            icon: CupertinoIcons.xmark,
            height: 40,
            tier: s.glassTier,
            insideGlass: true,
            onTap: ctrl.cancelAppUpdateDownload,
          ),
        ] else ...[
          const SizedBox(height: 14),
          if (release != null && s.hasAppUpdate)
            GrassBagPrimaryGlassButton(
              label: hasLocalApk
                  ? '立即安装已下载 APK'
                  : (isAndroid && release.apkDownloadUrl != null
                      ? '下载并安装新版本'
                      : '前往下载新版本'),
              icon: hasLocalApk
                  ? CupertinoIcons.checkmark_shield_fill
                  : CupertinoIcons.arrow_down_circle_fill,
              tier: s.glassTier,
              insideGlass: true,
              onTap: () => unawaited(ctrl.downloadAndInstallAppUpdate()),
            )
          else
            GrassBagPrimaryGlassButton(
              label: s.checkingAppUpdate ? '正在检查更新…' : '重新检查更新',
              icon: CupertinoIcons.refresh,
              tier: s.glassTier,
              insideGlass: true,
              enabled: !s.checkingAppUpdate,
              onTap: s.checkingAppUpdate
                  ? null
                  : () => unawaited(ctrl.checkForAppUpdate(manual: true)),
            ),
          const SizedBox(height: 10),
          if (release != null &&
              s.hasAppUpdate &&
              hasLocalApk &&
              isAndroid &&
              release.apkDownloadUrl != null) ...[
            Row(
              children: [
                Expanded(
                  child: GrassBagSecondaryGlassButton(
                    label: '重新下载',
                    icon: CupertinoIcons.arrow_clockwise,
                    height: 42,
                    tier: s.glassTier,
                    insideGlass: true,
                    onTap: () => unawaited(ctrl.downloadAndInstallAppUpdate(forceRedownload: true)),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: GrassBagSecondaryGlassButton(
                    label: '发布页',
                    icon: CupertinoIcons.arrow_up_right_square,
                    height: 42,
                    tier: s.glassTier,
                    insideGlass: true,
                    onTap: () => unawaited(ctrl.openAppReleasePage()),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 2),
            GrassBagSpringTap(
              enablePointerGlow: false,
              haptic: true,
              onTap: () {
                ctrl.skipAppUpdateVersion(release.versionKey);
                Navigator.of(context).pop();
              },
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 38),
                child: Center(
                  child: Text(
                    '跳过此版本',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                      color: t.text3,
                    ),
                  ),
                ),
              ),
            ),
          ] else
            Row(
              children: [
                Expanded(
                  child: GrassBagSecondaryGlassButton(
                    label: '发布页',
                    icon: CupertinoIcons.arrow_up_right_square,
                    height: 42,
                    tier: s.glassTier,
                    insideGlass: true,
                    onTap: () => unawaited(ctrl.openAppReleasePage()),
                  ),
                ),
                if (release != null && s.hasAppUpdate) ...[
                  const SizedBox(width: 8),
                  Expanded(
                    child: GrassBagSecondaryGlassButton(
                      label: '跳过此版本',
                      height: 42,
                      tier: s.glassTier,
                      insideGlass: true,
                      onTap: () {
                        ctrl.skipAppUpdateVersion(release.versionKey);
                        Navigator.of(context).pop();
                      },
                    ),
                  ),
                ],
              ],
            ),
        ],
      ],
    );
  }
}

/// Dedicated "关于与更新" Settings detail view with real PackageInfo version readout,
/// GitHub Releases update trigger, changelog preview, and repository links.
class AppAboutAndUpdateView extends ConsumerWidget {
  const AppAboutAndUpdateView({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(
      appProvider.select(
        (st) => (
          glassTier: st.glassTier,
          appVersion: st.appVersion,
          appBuildNumber: st.appBuildNumber,
          appVersionLabel: st.appVersionLabel,
          appUpdateInfo: st.appUpdateInfo,
          hasAppUpdate: st.hasAppUpdate,
          hasUnignoredAppUpdate: st.hasUnignoredAppUpdate,
          checkingAppUpdate: st.checkingAppUpdate,
          appUpdateError: st.appUpdateError,
          lastAppUpdateCheckedAt: st.lastAppUpdateCheckedAt,
          skippedAppUpdateVersion: st.skippedAppUpdateVersion,
          appUpdateDownloading: st.appUpdateDownloading,
          appUpdateDownloadProgress: st.appUpdateDownloadProgress,
          appUpdateDownloadBytes: st.appUpdateDownloadBytes,
          appUpdateTotalBytes: st.appUpdateTotalBytes,
          appUpdateDownloadSpeedBytesPerSec: st.appUpdateDownloadSpeedBytesPerSec,
          appUpdateDownloadSource: st.appUpdateDownloadSource,
          appUpdateLocalApkPath: st.appUpdateLocalApkPath,
        ),
      ),
    );
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final release = s.appUpdateInfo;

    final statusText = s.checkingAppUpdate
        ? '正在通过国内镜像检查新版本…'
        : s.hasAppUpdate && release != null
            ? '发现新版本 v${release.versionLabel}${release.formattedApkSize.isNotEmpty ? '（${release.formattedApkSize}）' : ''}'
            : (s.appUpdateError != null && s.appUpdateError!.isNotEmpty)
                ? s.appUpdateError!
                : (s.lastAppUpdateCheckedAt != null
                    ? '已是最新版本 · 上次检测 ${_formatTime(s.lastAppUpdateCheckedAt!.toLocal())}'
                    : '下载前自动并行测速优选最快镜像线路，失败自动切换备用源与 GitHub 官方源');

    final platformLabel = kIsWeb
        ? 'GrassBag 网页端'
        : (defaultTargetPlatform == TargetPlatform.android
            ? 'GrassBag Android 客户端'
            : (GrassBagAppleNativeUi.isMacOs
                ? 'GrassBag macOS 客户端'
                : (GrassBagAppleNativeUi.isIpad(context)
                    ? 'GrassBag iPadOS 客户端'
                    : 'GrassBag iOS 客户端')));
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final isLiquid = ambientTier == GrassBagGlassTier.liquid;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final dividerThickness = highContrast ? 1.0 : 0.5;
    final dividerColor = highContrast
        ? t.sepStrong
        : isSolid
            ? t.sep
            : (t.isDark
                ? Colors.white.withValues(alpha: isLiquid ? 0.065 : 0.085)
                : Color(isLiquid ? 0x100E1E32 : 0x150E1E32));

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 4, 8, 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const _UpdateBrandEmblem(
                key: ValueKey('app-about-brand-icon'),
                size: 74,
                borderRadius: 21,
              ),
              const SizedBox(height: 8),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    'GrassBag',
                    style: TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.45,
                      color: t.text,
                    ),
                  ),
                  const SizedBox(width: 8),
                  _UpdateStatusPill(
                    label: kGrassBagBuildChannel == 'beta' ? 'Beta' : 'Stable',
                    accent: t.primary,
                  ),
                ],
              ),
              const SizedBox(height: 5),
              Text(
                '当前版本 v${s.appVersionLabel}',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w500,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: t.text2,
                ),
              ),
              if (release != null && s.hasAppUpdate) ...[
                const SizedBox(height: 10),
                _VersionTransitionPill(
                  key: const ValueKey('app-about-version-pill'),
                  fromVersion: s.appVersionLabel,
                  toVersion: release.versionLabel,
                  centered: true,
                ),
              ],
              const SizedBox(height: 6),
              Text(
                platformLabel,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12, color: t.text3),
              ),
            ],
          ),
        ),
        if (s.appUpdateError != null && s.appUpdateError!.isNotEmpty) ...[
          GrassBagStatusBanner(
            tone: GrassBagBannerTone.warn,
            icon: CupertinoIcons.exclamationmark_triangle_fill,
            message: s.appUpdateError!,
            borderRadius: 16,
            padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
            trailing: GrassBagSecondaryGlassButton(
              label: '重试',
              height: 32,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              tier: s.glassTier,
              insideGlass: true,
              onTap: (s.checkingAppUpdate || s.appUpdateDownloading)
                  ? null
                  : () => unawaited(
                        s.hasAppUpdate
                            ? ctrl.downloadAndInstallAppUpdate()
                            : ctrl.checkForAppUpdate(manual: true),
                      ),
            ),
          ),
          const SizedBox(height: 12),
        ],
        if (!GrassBagAppleNativeUi.isIosOrIpad) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 7),
            child: Text(
              '软件更新',
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                letterSpacing: -0.1,
                color: t.text3,
              ),
            ),
          ),
          _UpdateNeutralGlassCard(
            borderRadius: 22,
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                GrassBagListTile(
                  leading: GrassBagFrostedIconBadge(
                    icon: s.hasAppUpdate
                        ? CupertinoIcons.arrow_down_circle_fill
                        : CupertinoIcons.checkmark_seal_fill,
                    accent: s.hasAppUpdate ? t.primary : t.ok,
                    size: 36,
                    borderRadius: 11,
                    iconSize: 17,
                  ),
                  title: Text(
                    s.hasAppUpdate && release != null
                        ? '发现新版本 v${release.versionLabel}'
                        : '检查新版本',
                  ),
                  subtitle: Text(
                    s.appUpdateDownloading
                        ? (s.appUpdateDownloadSource.isNotEmpty
                            ? '正在更新：${s.appUpdateDownloadSource}'
                            : '正在下载安装包…')
                        : (s.hasAppUpdate
                            ? (GrassBagNativeBridge.instance.isAndroidNative
                                ? '查看更新日志并下载 APK'
                                : '查看更新日志并前往下载')
                            : (GrassBagNativeBridge.instance.isAndroidNative
                                ? '每 6 小时自动检测更新'
                                : '检查 GitHub Releases 最新版本')),
                  ),
                  trailing: s.checkingAppUpdate
                      ? SizedBox(
                          width: 64,
                          height: 32,
                          child: Center(
                            child: GrassBagActivityIndicator(radius: 9, color: t.primary),
                          ),
                        )
                      : GrassBagSecondaryGlassButton(
                          label: s.appUpdateDownloading
                              ? '下载中…'
                              : (s.hasAppUpdate ? '去更新' : '检查更新'),
                          height: 32,
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          tier: s.glassTier,
                          insideGlass: true,
                          accentForeground: s.hasAppUpdate,
                          onTap: () {
                            if (s.hasAppUpdate) {
                              unawaited(showAppUpdateSheet(context, ref));
                            } else {
                              unawaited(() async {
                                final res = await ctrl.checkForAppUpdate(manual: true);
                                if (context.mounted &&
                                    res.ok &&
                                    res.release != null &&
                                    ref.read(appProvider).hasAppUpdate) {
                                  await showAppUpdateSheet(context, ref);
                                }
                              }());
                            }
                          },
                        ),
                  onTap: () {
                    if (s.hasAppUpdate) {
                      unawaited(showAppUpdateSheet(context, ref));
                    } else if (!s.checkingAppUpdate) {
                      unawaited(() async {
                        final res = await ctrl.checkForAppUpdate(manual: true);
                        if (context.mounted &&
                            res.ok &&
                            res.release != null &&
                            ref.read(appProvider).hasAppUpdate) {
                          await showAppUpdateSheet(context, ref);
                        }
                      }());
                    }
                  },
                ),
                if (s.appUpdateDownloading) ...[
                  Divider(
                    height: dividerThickness,
                    thickness: dividerThickness,
                    indent: 14,
                    endIndent: 14,
                    color: dividerColor,
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _DownloadProgressCard(
                          progress: s.appUpdateDownloadProgress,
                          receivedBytes: s.appUpdateDownloadBytes,
                          totalBytes: s.appUpdateTotalBytes,
                          speedBytesPerSec: s.appUpdateDownloadSpeedBytesPerSec,
                          sourceLabel: s.appUpdateDownloadSource,
                          frameless: true,
                        ),
                        const SizedBox(height: 12),
                        GrassBagSecondaryGlassButton(
                          label: '取消下载',
                          icon: CupertinoIcons.xmark,
                          height: 38,
                          tier: s.glassTier,
                          insideGlass: true,
                          onTap: ctrl.cancelAppUpdateDownload,
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 7, 12, 0),
            child: Text(
              statusText,
              style: TextStyle(fontSize: 11.5, height: 1.4, color: t.text3),
            ),
          ),
          const SizedBox(height: 18),
        ],
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 7),
          child: Text(
            '项目与发版渠道',
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              letterSpacing: -0.1,
              color: t.text3,
            ),
          ),
        ),
        _UpdateNeutralGlassCard(
          borderRadius: 22,
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              GrassBagListTile(
                leading: GrassBagFrostedIconBadge(
                  icon: CupertinoIcons.sparkles,
                  accent: t.isDark ? const Color(0xFF4AC885) : const Color(0xFF1F9D63),
                  size: 34,
                  borderRadius: 10.5,
                  iconSize: 16,
                ),
                title: const Text('欢迎与引导'),
                showChevron: true,
                onTap: () {
                  Navigator.of(context).push(
                    GrassBagPageRoute<void>(
                      builder: (_) => const OnboardingPage(isFirstLaunch: false),
                    ),
                  );
                },
              ),
              Divider(
                height: dividerThickness,
                thickness: dividerThickness,
                indent: 60,
                endIndent: 14,
                color: dividerColor,
              ),
              GrassBagListTile(
                leading: GrassBagFrostedIconBadge(
                  icon: CupertinoIcons.chevron_left_slash_chevron_right,
                  accent: t.isDark ? const Color(0xFF7FA3F2) : const Color(0xFF425EA8),
                  size: 34,
                  borderRadius: 10.5,
                  iconSize: 16,
                ),
                title: const Text('GitHub 开源仓库'),
                subtitle: const Text(kGrassBagGitHubRepo),
                showChevron: true,
                onTap: () => unawaited(ctrl.openGitHubRepoPage()),
              ),
              if (!GrassBagAppleNativeUi.isIosOrIpad) ...[
                Divider(
                  height: dividerThickness,
                  thickness: dividerThickness,
                  indent: 60,
                  endIndent: 14,
                  color: dividerColor,
                ),
                GrassBagListTile(
                  leading: GrassBagFrostedIconBadge(
                    icon: CupertinoIcons.cube_box_fill,
                    accent: t.primary,
                    size: 34,
                    borderRadius: 10.5,
                    iconSize: 16,
                  ),
                  title: Text(
                    GrassBagNativeBridge.instance.isAndroidNative
                        ? '全部历史版本与 APK 下载'
                        : '全部历史版本与安装包下载',
                  ),
                  subtitle: const Text('GitHub Releases · 双分支自动递增发版'),
                  showChevron: true,
                  onTap: () => unawaited(ctrl.openAppReleasePage()),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _MirrorRouteSelectorCard extends StatelessWidget {
  const _MirrorRouteSelectorCard({
    required this.probing,
    required this.results,
    required this.preferredUri,
    required this.disabled,
    required this.onRetest,
    required this.onSelectRoute,
  });

  final bool probing;
  final List<AppUpdateMirrorProbeResult> results;
  final String? preferredUri;
  final bool disabled;
  final VoidCallback onRetest;
  final ValueChanged<String?> onSelectRoute;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final fastestOk = results.where((r) => r.ok).firstOrNull;
    final activeUri = (preferredUri != null && preferredUri!.isNotEmpty)
        ? preferredUri
        : fastestOk?.uri.toString();
    final isAutoMode = preferredUri == null || preferredUri!.isEmpty;

    return GrassBagSheetSection(
      borderRadius: 16,
      showDividers: false,
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 11),
      children: [
        Row(
          children: [
            Icon(CupertinoIcons.speedometer, size: 14.5, color: t.primary),
            const SizedBox(width: 6),
            Text(
              '下载线路',
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: t.text,
              ),
            ),
            const SizedBox(width: 7),
            _UpdateStatusPill(
              label: probing ? '测速中…' : (isAutoMode ? '自动优选' : '手动指定'),
              accent: probing ? t.primary : (isAutoMode ? t.ok : t.primary),
              compact: true,
            ),
            const Spacer(),
            if (!isAutoMode && !disabled) ...[
              GrassBagSpringTap(
                enablePointerGlow: false,
                onTap: () => onSelectRoute(null),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  child: Text(
                    '恢复自动',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w500,
                      color: t.text2,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 4),
            ],
            GrassBagSpringTap(
              enablePointerGlow: false,
              enabled: !(probing || disabled),
              onTap: onRetest,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (probing)
                      GrassBagActivityIndicator(radius: 6, color: t.primary)
                    else
                      Icon(
                        CupertinoIcons.arrow_2_circlepath,
                        size: 12.5,
                        color: disabled ? t.text3 : t.primary,
                      ),
                    const SizedBox(width: 4),
                    Text(
                      probing ? '测速中' : '重新测速',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: (probing || disabled) ? t.text3 : t.primary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        if (results.isEmpty)
          Text(
            probing ? '正在并行测速多条镜像与直连线路，自动挑选最快通道…' : '点击下载时将自动并行测速并选择最快镜像线路',
            style: TextStyle(fontSize: 11.5, color: t.text3),
          )
        else
          GrassBagEdgeFadeMask(
            fadeFraction: 0.12,
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.only(right: 18),
              physics: const BouncingScrollPhysics(),
              child: Row(
                children: [
                  for (var i = 0; i < results.length; i++) ...[
                    if (i > 0) const SizedBox(width: 7),
                    _MirrorRouteChip(
                      result: results[i],
                      isFastest: fastestOk != null &&
                          results[i].uri.toString() == fastestOk.uri.toString(),
                      isSelected: activeUri != null &&
                          results[i].uri.toString() == activeUri,
                      disabled: disabled || !results[i].ok,
                      onTap: () {
                        final uriStr = results[i].uri.toString();
                        if (fastestOk != null && uriStr == fastestOk.uri.toString()) {
                          onSelectRoute(null);
                        } else {
                          onSelectRoute(uriStr);
                        }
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

class _MirrorRouteChip extends StatelessWidget {
  const _MirrorRouteChip({
    required this.result,
    required this.isFastest,
    required this.isSelected,
    required this.disabled,
    required this.onTap,
  });

  final AppUpdateMirrorProbeResult result;
  final bool isFastest;
  final bool isSelected;
  final bool disabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final isLiquid = ambientTier == GrassBagGlassTier.liquid;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final metricText = result.ok
        ? '${result.formattedSpeed}${result.latencyMs > 0 ? ' · ${result.latencyMs}ms' : ''}'
        : (result.error?.isNotEmpty == true ? result.error! : '不可用');
    final fillColor = isSelected
        ? t.primary.withValues(
            alpha: t.isDark
                ? (isSolid ? 0.24 : (isLiquid ? 0.16 : 0.195))
                : (isSolid ? 0.16 : (isLiquid ? 0.10 : 0.128)),
          )
        : (result.ok
            ? (t.isDark
                ? Colors.white.withValues(
                    alpha: isSolid ? 0.105 : (isLiquid ? 0.055 : 0.078),
                  )
                : Color(isSolid ? 0x150E1E32 : (isLiquid ? 0x0A0E1E32 : 0x0F0E1E32)))
            : (t.isDark
                ? Colors.white.withValues(
                    alpha: isSolid ? 0.065 : (isLiquid ? 0.028 : 0.044),
                  )
                : Color(isSolid ? 0x0C0E1E32 : (isLiquid ? 0x050E1E32 : 0x080E1E32))));
    final borderSide = highContrast
        ? BorderSide(color: t.sepStrong, width: 1.0)
        : BorderSide.none;
    final activeFg = t.isDark ? Color.lerp(t.primary, Colors.white, 0.24)! : t.primary;
    return GrassBagSpringTap(
      enablePointerGlow: false,
      haptic: true,
      enabled: !disabled,
      onTap: onTap,
      child: DecoratedBox(
        decoration: ShapeDecoration(
          color: fillColor,
          shape: RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(12),
            side: borderSide,
          ),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (isSelected) ...[
                    Icon(CupertinoIcons.checkmark_circle_fill, size: 12, color: activeFg),
                    const SizedBox(width: 4),
                  ],
                  Text(
                    result.label,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: isSelected ? FontWeight.w700 : FontWeight.w600,
                      color: result.ok ? (isSelected ? activeFg : t.text) : t.text3,
                    ),
                  ),
                  if (isFastest) ...[
                    const SizedBox(width: 5),
                    Text(
                      '最快',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        color: t.ok,
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 2),
              Text(
                metricText,
                style: TextStyle(
                  fontSize: 10.5,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: result.ok ? (isSelected ? activeFg : t.text2) : t.text3,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DownloadProgressCard extends StatelessWidget {
  const _DownloadProgressCard({
    required this.progress,
    required this.receivedBytes,
    required this.totalBytes,
    this.speedBytesPerSec = 0,
    this.sourceLabel = '',
    this.insideSheet = false,
    this.frameless = false,
  });

  final double? progress;
  final int receivedBytes;
  final int totalBytes;
  final int speedBytesPerSec;
  final String sourceLabel;
  final bool insideSheet;
  final bool frameless;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final determinate = progress != null && progress! >= 0;
    final pct = determinate ? (progress!.clamp(0.0, 1.0) * 100).round() : null;
    final bytesLabel = totalBytes > 0
        ? '${_formatBytes(receivedBytes)} / ${_formatBytes(totalBytes)}'
        : '已下载 ${_formatBytes(receivedBytes)}';
    final speedLabel = speedBytesPerSec > 0 ? ' · ${_formatSpeed(speedBytesPerSec)}' : '';
    final titleText = sourceLabel.isEmpty
        ? '正在下载 APK 安装包…'
        : (sourceLabel.startsWith('正在')
            ? sourceLabel
            : '正在通过 $sourceLabel 下载安装包…');
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                titleText,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: t.text),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              pct != null ? '$pct%' : (sourceLabel.startsWith('正在测速') ? '测速中' : '准备中'),
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                fontFeatures: const [FontFeature.tabularFigures()],
                color: t.primary,
              ),
            ),
          ],
        ),
        const SizedBox(height: 9),
        _UpdateFlatProgressBar(
          value: determinate ? progress!.clamp(0.0, 1.0) : null,
          color: t.primary,
        ),
        const SizedBox(height: 7),
        Row(
          children: [
            Expanded(
              child: Text(
                bytesLabel,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: t.text3,
                ),
              ),
            ),
            if (speedLabel.isNotEmpty)
              Text(
                _formatSpeed(speedBytesPerSec),
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: t.text2,
                ),
              ),
          ],
        ),
      ],
    );
    if (frameless) return content;
    if (insideSheet) {
      return GrassBagSheetSection(
        borderRadius: 16,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        children: [content],
      );
    }
    return _UpdateNeutralGlassCard(
      borderRadius: 16,
      padding: const EdgeInsets.all(12),
      child: content,
    );
  }
}

class _ReleaseNotesBlock extends StatelessWidget {
  const _ReleaseNotesBlock({required this.markdown});

  final String markdown;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final rawLines = markdown.split('\n').map((l) => l.trim()).where((l) => l.isNotEmpty).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final line in rawLines)
          Padding(
            padding: const EdgeInsets.only(bottom: 5),
            child: _renderLine(t, line),
          ),
      ],
    );
  }

  static final RegExp _inlineRe = RegExp(
    r'(\*\*[^*]+\*\*|`[^`]+`|\[[^\]]+\]\([^)]+\))',
  );

  List<InlineSpan> _parseInline(GrassBagTokens t, String text, TextStyle base) {
    final spans = <InlineSpan>[];
    var cursor = 0;
    for (final m in _inlineRe.allMatches(text)) {
      if (m.start > cursor) {
        spans.add(TextSpan(text: text.substring(cursor, m.start)));
      }
      final tok = m.group(0)!;
      if (tok.startsWith('**') && tok.endsWith('**') && tok.length > 4) {
        spans.add(
          TextSpan(
            text: tok.substring(2, tok.length - 2),
            style: base.copyWith(fontWeight: FontWeight.w700, color: t.text),
          ),
        );
      } else if (tok.startsWith('`') && tok.endsWith('`') && tok.length > 2) {
        spans.add(
          TextSpan(
            text: tok.substring(1, tok.length - 1),
            style: base.copyWith(
              fontFamily: 'monospace',
              fontSize: (base.fontSize ?? 12.5) - 0.8,
              color: t.text,
            ),
          ),
        );
      } else if (tok.startsWith('[')) {
        final closeBracket = tok.indexOf('](');
        final label = closeBracket > 1 ? tok.substring(1, closeBracket) : tok;
        final rawUrl = (closeBracket > 1 && tok.endsWith(')'))
            ? tok.substring(closeBracket + 2, tok.length - 1).trim()
            : '';
        final validHttp = rawUrl.startsWith('https://') || rawUrl.startsWith('http://');
        if (validHttp) {
          spans.add(
            WidgetSpan(
              alignment: PlaceholderAlignment.baseline,
              baseline: TextBaseline.alphabetic,
              child: Builder(
                builder: (linkCtx) => GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () {
                    final container = ProviderScope.containerOf(linkCtx, listen: false);
                    unawaited(container.read(appProvider.notifier).openExternalUrl(rawUrl));
                  },
                  child: Text(
                    label,
                    style: base.copyWith(
                      color: t.primary,
                      fontWeight: FontWeight.w500,
                      decoration: TextDecoration.underline,
                      decorationColor: t.primary.withValues(alpha: 0.45),
                    ),
                  ),
                ),
              ),
            ),
          );
        } else {
          spans.add(
            TextSpan(
              text: label,
              style: base.copyWith(color: t.primary, fontWeight: FontWeight.w500),
            ),
          );
        }
      } else {
        spans.add(TextSpan(text: tok));
      }
      cursor = m.end;
    }
    if (cursor < text.length) {
      spans.add(TextSpan(text: text.substring(cursor)));
    }
    return spans;
  }

  Widget _renderLine(GrassBagTokens t, String line) {
    if (line.startsWith('# ')) {
      return Padding(
        padding: const EdgeInsets.only(top: 5),
        child: Text(
          line.substring(2).trim(),
          style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: t.text),
        ),
      );
    }
    if (line.startsWith('## ')) {
      return Padding(
        padding: const EdgeInsets.only(top: 4),
        child: Text(
          line.substring(3).trim(),
          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: t.text),
        ),
      );
    }
    if (line.startsWith('### ')) {
      return Padding(
        padding: const EdgeInsets.only(top: 3),
        child: Text(
          line.substring(4).trim(),
          style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: t.text),
        ),
      );
    }
    final isBullet = line.startsWith('- ') || line.startsWith('* ');
    final clean = (isBullet ? line.substring(2) : line).trim();
    final bodyStyle = TextStyle(fontSize: 12.5, height: 1.45, color: t.text2);
    final rich = Text.rich(
      TextSpan(style: bodyStyle, children: _parseInline(t, clean, bodyStyle)),
    );
    if (isBullet) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 6, right: 7),
            child: Container(
              width: 4.5,
              height: 4.5,
              decoration: BoxDecoration(color: t.primary, shape: BoxShape.circle),
            ),
          ),
          Expanded(child: rich),
        ],
      );
    }
    return rich;
  }
}

String _formatBytes(int bytes) {
  if (bytes >= 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  if (bytes >= 1024) {
    return '${(bytes / 1024).toStringAsFixed(0)} KB';
  }
  return '$bytes B';
}

String _formatSpeed(int bytesPerSec) {
  if (bytesPerSec >= 1024 * 1024) {
    return '${(bytesPerSec / (1024 * 1024)).toStringAsFixed(1)} MB/s';
  }
  if (bytesPerSec >= 1024) {
    return '${(bytesPerSec / 1024).toStringAsFixed(0)} KB/s';
  }
  return '$bytesPerSec B/s';
}

String _formatDate(DateTime dt) {
  final y = dt.year.toString().padLeft(4, '0');
  final m = dt.month.toString().padLeft(2, '0');
  final d = dt.day.toString().padLeft(2, '0');
  return '$y-$m-$d';
}

String _formatTime(DateTime dt) {
  final h = dt.hour.toString().padLeft(2, '0');
  final m = dt.minute.toString().padLeft(2, '0');
  return '$h:$m';
}

/// Calm, uniform Apple iOS 27 translucent glass card using native
/// [GrassBagFresnelGlassSurface] (`elevated: false`, `paintTopSheen: false`)
/// with zero diagonal glossy gradients or heavy drop shadows.
class _UpdateNeutralGlassCard extends StatelessWidget {
  const _UpdateNeutralGlassCard({
    required this.child,
    this.borderRadius = 22.0,
    this.padding,
  });

  final Widget child;
  final double borderRadius;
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
            ? Color.lerp(t.cardSolid, Colors.white, isLiquid ? 0.05 : 0.07)!
                .withValues(alpha: isLiquid ? 0.52 : 0.68)
            : Colors.white.withValues(alpha: isLiquid ? 0.72 : 0.84));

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

/// Calm, uniform micro-frosted superellipse GrassBag brand emblem powered by
/// [GrassBagFrostedIconBadge] and the transparent vector [GrassBagMascot] —
/// zero pure-white PNG square, zero diagonal glossy highlight slash, zero
/// colored drop shadow, and zero tinted Fresnel rim.
class _UpdateBrandEmblem extends StatelessWidget {
  const _UpdateBrandEmblem({
    super.key,
    required this.size,
    required this.borderRadius,
    this.compactHalo = false,
  });

  final double size;
  final double borderRadius;
  final bool compactHalo;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return Padding(
      padding: EdgeInsets.symmetric(vertical: compactHalo ? 2 : 4),
      child: GrassBagFrostedIconBadge(
        accent: t.primary,
        size: size,
        borderRadius: borderRadius,
        child: GrassBagMascot(size: size * 0.68),
      ),
    );
  }
}

/// Flat-translucent semantic status pill without nested glass refraction.
/// Removes the unconditional `0.5px` micro-border outside High Contrast mode,
/// keeping a `1.0px` [GrassBagTokens.sepStrong] hairline only when High Contrast
/// is enabled, and adapts fill translucency across `liquid` / `frosted` / `solid`.
class _UpdateStatusPill extends StatelessWidget {
  const _UpdateStatusPill({
    required this.label,
    required this.accent,
    this.neutral = false,
    this.showDot = false,
    this.compact = false,
  });

  final String label;
  final Color accent;
  final bool neutral;
  final bool showDot;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final isLiquid = ambientTier == GrassBagGlassTier.liquid;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final fg = neutral
        ? t.text3
        : (t.isDark ? Color.lerp(accent, Colors.white, 0.22)! : accent);
    final bg = neutral
        ? (t.isDark
            ? Colors.white.withValues(
                alpha: isSolid ? 0.115 : (isLiquid ? 0.065 : 0.088),
              )
            : Color(isSolid ? 0x160E1E32 : (isLiquid ? 0x0C0E1E32 : 0x100E1E32)))
        : accent.withValues(
            alpha: t.isDark
                ? (isSolid ? 0.23 : (isLiquid ? 0.16 : 0.195))
                : (isSolid ? 0.155 : (isLiquid ? 0.10 : 0.128)),
          );
    final side = highContrast
        ? BorderSide(color: t.sepStrong, width: 1.0)
        : BorderSide.none;

    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 7.5 : 8.5,
        vertical: compact ? 2.0 : 2.5,
      ),
      decoration: ShapeDecoration(
        color: bg,
        shape: StadiumBorder(side: side),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (showDot) ...[
            Container(
              width: 5,
              height: 5,
              decoration: BoxDecoration(color: fg, shape: BoxShape.circle),
            ),
            const SizedBox(width: 5),
          ],
          Text(
            label,
            style: TextStyle(
              fontSize: compact ? 10.5 : 11,
              fontWeight: FontWeight.w600,
              letterSpacing: -0.1,
              color: fg,
            ),
          ),
        ],
      ),
    );
  }
}

/// Minimal flat-translucent version transition capsule (`vOld → vNew`) using
/// tabular numerals, borderless outside High Contrast mode, and adapting fill
/// translucency across `liquid` / `frosted` / `solid`.
class _VersionTransitionPill extends StatelessWidget {
  const _VersionTransitionPill({
    super.key,
    required this.fromVersion,
    required this.toVersion,
    this.centered = false,
    this.compact = false,
  });

  final String fromVersion;
  final String toVersion;
  final bool centered;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final isLiquid = ambientTier == GrassBagGlassTier.liquid;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final activeFg = t.isDark ? Color.lerp(t.primary, Colors.white, 0.24)! : t.primary;
    final bg = t.primary.withValues(
      alpha: t.isDark
          ? (isSolid ? 0.21 : (isLiquid ? 0.13 : 0.168))
          : (isSolid ? 0.14 : (isLiquid ? 0.08 : 0.11)),
    );
    final side = highContrast
        ? BorderSide(color: t.sepStrong, width: 1.0)
        : BorderSide.none;

    return Align(
      alignment: centered ? Alignment.center : Alignment.centerLeft,
      child: Container(
        padding: EdgeInsets.symmetric(
          horizontal: compact ? 10 : 11,
          vertical: compact ? 3 : 4.5,
        ),
        decoration: ShapeDecoration(
          color: bg,
          shape: StadiumBorder(side: side),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Text(
                'v$fromVersion',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: t.text2,
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 7),
              child: Icon(
                CupertinoIcons.arrow_right,
                size: 11.5,
                color: activeFg.withValues(alpha: 0.72),
              ),
            ),
            Flexible(
              child: Text(
                'v$toVersion',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: activeFg,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Flat-translucent capsule progress bar, borderless outside High Contrast mode,
/// adapting track contrast across `liquid` / `frosted` / `solid` (falls back to
/// [GrassBagProgressBar] when indeterminate).
class _UpdateFlatProgressBar extends StatelessWidget {
  const _UpdateFlatProgressBar({
    required this.value,
    required this.color,
  });

  final double? value;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final isLiquid = ambientTier == GrassBagGlassTier.liquid;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final trackColor = t.isDark
        ? Colors.white.withValues(
            alpha: isSolid ? 0.14 : (isLiquid ? 0.085 : 0.112),
          )
        : Color(isSolid ? 0x1C0E1E32 : (isLiquid ? 0x110E1E32 : 0x160E1E32));
    if (value == null) {
      return GrassBagProgressBar(
        value: null,
        height: 6,
        color: color,
        trackColor: trackColor,
      );
    }
    final clamped = value!.clamp(0.0, 1.0);
    final fillFg = t.isDark ? Color.lerp(color, Colors.white, 0.14)! : color;
    final trackSide = highContrast
        ? BorderSide(color: t.sepStrong, width: 1.0)
        : BorderSide.none;
    return Container(
      height: 6.5,
      decoration: ShapeDecoration(
        color: trackColor,
        shape: StadiumBorder(side: trackSide),
      ),
      clipBehavior: Clip.antiAlias,
      child: Align(
        alignment: Alignment.centerLeft,
        child: FractionallySizedBox(
          widthFactor: clamped,
          heightFactor: 1.0,
          child: DecoratedBox(
            decoration: ShapeDecoration(
              color: fillFg,
              shape: const StadiumBorder(),
            ),
          ),
        ),
      ),
    );
  }
}
