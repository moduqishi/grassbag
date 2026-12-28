import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../data/grassbag_storage.dart';
import '../kernel/agent_kernel_port.dart';
import '../kernel/kernel_models.dart';
import '../state/app_state.dart' show kDefaultAgentKernel;
import '../ui/web/web_embed.dart';
import 'temporary_photo.dart';

enum LocalBridgeState {
  unknown,
  missing,
  bundled,
  different;

  String get description => switch (this) {
    unknown => '暂无法确认当前插件版本',
    missing => '尚未安装，随本机引擎初始化',
    bundled => '当前使用 App 随附版本',
    different => '本机版本与本 App 随附版本不同',
  };
}

/// Whether this installation can set up its local runtime, not whether it is running.
enum LocalRuntimeSetupState {
  unknown,
  available,
  osUnsupported,
  hostUnavailable,
  manifestMissing;

  bool get isBlocked => switch (this) {
    osUnsupported || hostUnavailable || manifestMissing => true,
    unknown || available => false,
  };
}

@immutable
class NativeRuntimeStatus {
  const NativeRuntimeStatus({
    this.initialized = false,
    this.containerExtracted = false,
    this.slotExtracted = false,
    this.slotAvailabilityKnown = false,
    this.engineState = 'stopped',
    this.engineRunning = false,
    this.engineError,
    this.localSetupState = LocalRuntimeSetupState.unknown,
    this.minimumLocalOsMajor,
    this.activeSlot = 'slot-a',
    this.lkgSlot = 'slot-a',
    this.canRollback = false,
    String? dshVersion,
    this.dshBootstrapVersion = '',
    this.dshPrevVersion = '',
    this.bridgeVersion = '0.1.0',
    this.localBridgeState = LocalBridgeState.unknown,
    this.localBridgeInstalledVersion = '',
    this.localBridgeArchiveSha256 = '',
    this.containerVersion = 'Ubuntu 24.04.5 · Node 24.22.3',
    this.executorMode = 'proot',
    this.configuredExecutorMode = 'proot',
    this.ishAvailable = true,
    this.hasTawcroot = false,
    this.hasProot = false,
    this.hasBundledAssets = false,
    this.hasBundledRuntimePayloads = false,
    this.runtimeDelivery = 'remote',
    this.runtimeReleaseTag = '',
    this.rebuildToken = '',
    this.runtimeTotalBytes = 0,
    int? runtimeDownloadBytes,
    this.hasPartialDownload = false,
    this.isMeteredNetwork = false,
    this.customRuntimeMirrorUrl = '',
    this.bootstrapActive = false,
    this.homePath = '/root',
    this.homeSizeKb = 0,
    this.bridgeSocketPath = '',
    this.bridgeHttpUrl = 'http://127.0.0.1:13080',
    this.dshWebUrl = 'http://127.0.0.1:13080',
    this.bridgeToken = '',
    this.phoneSocketPath = '',
    this.droidSocketPath = '',
    this.udsReady = false,
    this.bridgeReady = false,
    this.sdcardMounted = false,
    this.useSystemProxy = false,
    this.installedToolkits = const [],
    this.toolkitInventoryComplete = false,
    this.deviceAbi = 'arm64-v8a',
    this.sdkInt = 35,
  })  : _dshVersion = dshVersion,
        _reportedDownloadBytes = runtimeDownloadBytes;

  factory NativeRuntimeStatus.fromMap(
    Map<Object?, Object?> m, {
    AgentKernelPort? kernel,
    KernelRuntimeDescriptor? descriptor,
  }) {
    final resolvedDescriptor =
        descriptor ?? kernel?.descriptor ?? kDefaultAgentKernel.descriptor;
    final rawToolkits = m['installedToolkits'];
    final toolkits = rawToolkits is List
        ? rawToolkits.map((e) => e?.toString() ?? '').where((s) => s.isNotEmpty).toList(growable: false)
        : const <String>[];
    final execMode = m['executorMode']?.toString() ?? 'proot';
    return NativeRuntimeStatus(
      initialized: m['initialized'] == true,
      containerExtracted: m['containerExtracted'] == true,
      slotExtracted: m['slotExtracted'] == true,
      slotAvailabilityKnown: m['slotExtracted'] is bool &&
          m['canRollback'] is bool &&
          m['initialized'] is bool &&
          m['engineRunning'] is bool &&
          m['engineState'] is String &&
          m['ok'] != false &&
          m['error'] == null,
      engineState: m['engineState']?.toString() ?? 'stopped',
      engineRunning: m['engineRunning'] == true,
      engineError: m['engineError']?.toString(),
      localSetupState: switch (m['localSetupState']) {
        'available' => LocalRuntimeSetupState.available,
        'os_unsupported' => LocalRuntimeSetupState.osUnsupported,
        'host_unavailable' => LocalRuntimeSetupState.hostUnavailable,
        'manifest_missing' => LocalRuntimeSetupState.manifestMissing,
        _ => LocalRuntimeSetupState.unknown,
      },
      minimumLocalOsMajor: switch (m['minimumLocalOsMajor']) {
        final int major when major > 0 && major < 100 => major,
        _ => null,
      },
      activeSlot: m['activeSlot']?.toString() ?? 'slot-a',
      lkgSlot: m['lkgSlot']?.toString() ?? 'slot-a',
      canRollback: m['canRollback'] == true,
      dshVersion:
          m['dshVersion']?.toString() ?? resolvedDescriptor.effectiveDefaultCoreVersion,
      dshBootstrapVersion: m['dshBootstrapVersion']?.toString() ?? '',
      dshPrevVersion: m['dshPrevVersion']?.toString() ?? '',
      bridgeVersion: m['bridgeVersion']?.toString() ?? '0.1.0',
      localBridgeState: switch (m['localBridgeState']) {
        'missing' => LocalBridgeState.missing,
        'bundled' => LocalBridgeState.bundled,
        'different' => LocalBridgeState.different,
        _ => LocalBridgeState.unknown,
      },
      localBridgeInstalledVersion: switch (m['localBridgeInstalledVersion']) {
        final String v when _bridgePackageVersion.hasMatch(v) => v,
        _ => '',
      },
      localBridgeArchiveSha256: switch (m['localBridgeArchiveSha256']) {
        final String v when _bridgeArchiveSha256.hasMatch(v) => v,
        _ => '',
      },
      containerVersion: m['containerVersion']?.toString() ?? 'Ubuntu 24.04.5 · Node 24.22.3',
      executorMode: execMode,
      configuredExecutorMode: m['configuredExecutorMode']?.toString() ?? execMode,
      ishAvailable: m['ishAvailable'] is bool
          ? m['ishAvailable'] == true
          : execMode != 'nodemobile-only',
      hasTawcroot: m['hasTawcroot'] == true,
      hasProot: m['hasProot'] == true,
      hasBundledAssets: m['hasBundledAssets'] == true,
      hasBundledRuntimePayloads: m['hasBundledRuntimePayloads'] == true,
      runtimeDelivery: m['runtimeDelivery']?.toString() ??
          (m['hasBundledRuntimePayloads'] == true ? 'bundled' : 'remote'),
      runtimeReleaseTag: m['runtimeReleaseTag']?.toString() ?? '',
      rebuildToken: m['rebuildToken']?.toString() ?? '',
      runtimeTotalBytes: (m['runtimeTotalBytes'] as num?)?.toInt() ?? 0,
      runtimeDownloadBytes: (m['runtimeDownloadBytes'] as num?)?.toInt(),
      hasPartialDownload: m['hasPartialDownload'] == true,
      isMeteredNetwork: m['isMeteredNetwork'] == true,
      customRuntimeMirrorUrl: m['customRuntimeMirrorUrl']?.toString() ?? '',
      bootstrapActive: m['bootstrapActive'] == true,
      homePath: m['homePath']?.toString() ?? '/root',
      homeSizeKb: (m['homeSizeKb'] as num?)?.toInt() ?? 0,
      bridgeSocketPath: m['bridgeSocketPath']?.toString() ?? '',
      bridgeHttpUrl: m['bridgeHttpUrl']?.toString() ?? 'http://127.0.0.1:13080',
      dshWebUrl: m['dshWebUrl']?.toString() ??
          m['bridgeHttpUrl']?.toString() ??
          'http://127.0.0.1:13080',
      bridgeToken: m['bridgeToken']?.toString() ?? '',
      phoneSocketPath: m['phoneSocketPath']?.toString() ?? '',
      droidSocketPath: m['droidSocketPath']?.toString() ?? '',
      udsReady: m['udsReady'] == true,
      bridgeReady: m['bridgeReady'] == true,
      sdcardMounted: m['sdcardMounted'] == true,
      useSystemProxy: m['useSystemProxy'] == true,
      installedToolkits: toolkits,
      toolkitInventoryComplete: m['toolkitInventoryComplete'] == true &&
          rawToolkits is List && rawToolkits.every((value) => value is String),
      deviceAbi: m['deviceAbi']?.toString() ?? 'arm64-v8a',
      sdkInt: (m['sdkInt'] as num?)?.toInt() ?? 35,
    );
  }

  final bool initialized;
  final bool containerExtracted;
  final bool slotExtracted;

  /// Both active and rollback slot facts are reported, not defaulted from
  /// a pending, legacy or failed status response.
  final bool slotAvailabilityKnown;
  final String engineState;
  final bool engineRunning;
  final String? engineError;
  final LocalRuntimeSetupState localSetupState;
  final int? minimumLocalOsMajor;
  final String activeSlot;
  final String lkgSlot;
  final bool canRollback;
  final String? _dshVersion;
  String get dshVersion =>
      _dshVersion ?? kDefaultAgentKernel.descriptor.effectiveDefaultCoreVersion;
  final String dshBootstrapVersion;
  final String dshPrevVersion;
  final String bridgeVersion;
  final LocalBridgeState localBridgeState;
  static final _bridgePackageVersion =
      RegExp(r'^[0-9]{1,9}\.[0-9]{1,9}\.[0-9]{1,9}(?:[+-][0-9A-Za-z.+-]{1,64})?$');
  static final _bridgeArchiveSha256 = RegExp(r'^[0-9a-f]{64}$');

  final String localBridgeInstalledVersion;
  final String localBridgeArchiveSha256;

  String get localBridgeIdentityLabel {
    final installed = localBridgeInstalledVersion.trim();
    if (installed.isEmpty || localBridgeState == LocalBridgeState.missing) {
      return localBridgeState.description;
    }
    return switch (localBridgeState) {
      LocalBridgeState.bundled => '已安装 v$installed · App 随附构建',
      LocalBridgeState.different => '已安装 v$installed · 与 App 随附构建不同',
      LocalBridgeState.unknown => '已安装 v$installed · 当前构建未核对',
      LocalBridgeState.missing => localBridgeState.description,
    };
  }
  final String containerVersion;
  final String executorMode;
  final String configuredExecutorMode;
  final bool ishAvailable;
  final bool hasTawcroot;
  final bool hasProot;
  final bool hasBundledAssets;
  final bool hasBundledRuntimePayloads;
  final String runtimeDelivery;
  final String runtimeReleaseTag;
  final String rebuildToken;
  final int runtimeTotalBytes;
  // Older hosts can omit the estimate. An explicit zero is meaningful:
  // Android found all bytes in its cache but has not verified the hashes yet.
  final int? _reportedDownloadBytes;
  int get runtimeDownloadBytes => _reportedDownloadBytes ?? 0;
  final bool hasPartialDownload;
  final bool isMeteredNetwork;
  final String customRuntimeMirrorUrl;
  final bool bootstrapActive;
  final String homePath;
  final int homeSizeKb;
  final String bridgeSocketPath;
  final String bridgeHttpUrl;
  final String dshWebUrl;
  final String bridgeToken;
  final String phoneSocketPath;
  final String droidSocketPath;
  final bool udsReady;
  final bool bridgeReady;
  final bool sdcardMounted;
  final bool useSystemProxy;
  final List<String> installedToolkits;
  final bool toolkitInventoryComplete;
  final String deviceAbi;
  final int sdkInt;

  /// Planned deployment target, kept distinct from the installed core.
  String get bootstrapCoreLabel => formatBootstrapCoreLabel();

  /// Planned deployment target formatted for [descriptor] / [kernel]
  /// (defaults to [kDefaultAgentKernel]).
  String formatBootstrapCoreLabel({
    AgentKernelPort? kernel,
    KernelRuntimeDescriptor? descriptor,
  }) {
    final resolved =
        descriptor ?? kernel?.descriptor ?? kDefaultAgentKernel.descriptor;
    return resolved.formatBootstrapCoreLabel(dshBootstrapVersion);
  }

  /// True when the thin APK requires downloading container/kernel bundles online.
  bool get requiresOnlineDownload => !hasBundledRuntimePayloads && runtimeDownloadBytes > 0;

  // Repair of an installed slot can also fetch a replacement rootfs. This
  // describes a bootstrap request, not the health of the running installation.
  bool get bootstrapMayDownload =>
      !hasBundledRuntimePayloads &&
      (!initialized || runtimeTotalBytes > 0 || runtimeDownloadBytes > 0 || hasPartialDownload);

  bool get cachedRuntimePendingVerification => !initialized && hasCompleteBootstrapCache;

  bool get hasCompleteBootstrapCache =>
      !hasBundledRuntimePayloads &&
      hasPartialDownload &&
      runtimeTotalBytes > 0 &&
      _reportedDownloadBytes == 0;

  /// Consent covers the download shown, not a later cache miss, route or release.
  /// Ignore unrelated changes like log, service or toolkit status updates.
  bool sameBootstrapRequest(NativeRuntimeStatus other) =>
      localSetupState == other.localSetupState &&
      minimumLocalOsMajor == other.minimumLocalOsMajor &&
      initialized == other.initialized &&
      bootstrapActive == other.bootstrapActive &&
      hasBundledRuntimePayloads == other.hasBundledRuntimePayloads &&
      runtimeReleaseTag == other.runtimeReleaseTag &&
      dshBootstrapVersion == other.dshBootstrapVersion &&
      customRuntimeMirrorUrl == other.customRuntimeMirrorUrl &&
      rebuildToken == other.rebuildToken &&
      (rebuildToken.isEmpty || runtimeDelivery == other.runtimeDelivery) &&
      runtimeTotalBytes == other.runtimeTotalBytes &&
      _reportedDownloadBytes == other._reportedDownloadBytes &&
      hasPartialDownload == other.hasPartialDownload &&
      isMeteredNetwork == other.isMeteredNetwork;

  /// Remaining bytes, never the full archive size on a partial transfer.
  /// A legacy host reporting only its total can still estimate a fresh install.
  String get formattedDownloadSize {
    if (cachedRuntimePendingVerification) return '0 MB';
    final bytes = _reportedDownloadBytes ?? (hasPartialDownload ? 0 : runtimeTotalBytes);
    if (bytes <= 0) return '';
    final mb = bytes / (1024.0 * 1024.0);
    if (mb < 1.0) return '< 1 MB';
    if (mb < 10.0) return '${mb.toStringAsFixed(1)} MB';
    return '${mb.round()} MB';
  }

  String get runtimeDownloadSummary {
    if (cachedRuntimePendingVerification) return '已缓存，待校验';
    final size = formattedDownloadSize;
    if (size.isEmpty) return '下载量待确认';
    return hasPartialDownload ? '还需约 $size' : '约 $size';
  }

  String get runtimeDownloadBadge =>
      cachedRuntimePendingVerification ? '待校验' : (hasPartialDownload ? '待续传' : '待下载');

  /// Short display label for the configured download mirror setting.
  String get runtimeMirrorDisplayLabel {
    final raw = customRuntimeMirrorUrl.trim();
    if (raw.isEmpty) return '自动择优';
    final uri = Uri.tryParse(raw);
    if (uri != null && uri.host.isNotEmpty) return uri.host;
    return raw;
  }

  NativeRuntimeStatus copyWith({
    bool? initialized,
    bool? engineRunning,
    String? engineState,
    String? engineError,
    bool clearEngineError = false,
    String? bridgeSocketPath,
    String? bridgeHttpUrl,
    String? dshWebUrl,
    String? bridgeToken,
    bool? udsReady,
    bool? bridgeReady,
    String? dshVersion,
    String? executorMode,
    String? configuredExecutorMode,
    bool? ishAvailable,
    String? customRuntimeMirrorUrl,
    List<String>? installedToolkits,
    bool? toolkitInventoryComplete,
  }) {
    return NativeRuntimeStatus(
      initialized: initialized ?? this.initialized,
      containerExtracted: containerExtracted,
      slotExtracted: slotExtracted,
      slotAvailabilityKnown: slotAvailabilityKnown,
      engineState: engineState ?? this.engineState,
      engineRunning: engineRunning ?? this.engineRunning,
      engineError: clearEngineError ? null : (engineError ?? this.engineError),
      localSetupState: localSetupState,
      minimumLocalOsMajor: minimumLocalOsMajor,
      activeSlot: activeSlot,
      lkgSlot: lkgSlot,
      canRollback: canRollback,
      dshVersion: dshVersion ?? _dshVersion,
      dshBootstrapVersion: dshBootstrapVersion,
      dshPrevVersion: dshPrevVersion,
      bridgeVersion: bridgeVersion,
      localBridgeState: localBridgeState,
      localBridgeInstalledVersion: localBridgeInstalledVersion,
      localBridgeArchiveSha256: localBridgeArchiveSha256,
      containerVersion: containerVersion,
      executorMode: executorMode ?? this.executorMode,
      configuredExecutorMode: configuredExecutorMode ?? this.configuredExecutorMode,
      ishAvailable: ishAvailable ?? this.ishAvailable,
      hasTawcroot: hasTawcroot,
      hasProot: hasProot,
      hasBundledAssets: hasBundledAssets,
      hasBundledRuntimePayloads: hasBundledRuntimePayloads,
      runtimeDelivery: runtimeDelivery,
      runtimeReleaseTag: runtimeReleaseTag,
      rebuildToken: rebuildToken,
      runtimeTotalBytes: runtimeTotalBytes,
      runtimeDownloadBytes: _reportedDownloadBytes,
      hasPartialDownload: hasPartialDownload,
      isMeteredNetwork: isMeteredNetwork,
      customRuntimeMirrorUrl: customRuntimeMirrorUrl ?? this.customRuntimeMirrorUrl,
      bootstrapActive: bootstrapActive,
      homePath: homePath,
      homeSizeKb: homeSizeKb,
      bridgeSocketPath: bridgeSocketPath ?? this.bridgeSocketPath,
      bridgeHttpUrl: bridgeHttpUrl ?? this.bridgeHttpUrl,
      dshWebUrl: dshWebUrl ?? this.dshWebUrl,
      bridgeToken: bridgeToken ?? this.bridgeToken,
      phoneSocketPath: phoneSocketPath,
      droidSocketPath: droidSocketPath,
      udsReady: udsReady ?? this.udsReady,
      bridgeReady: bridgeReady ?? this.bridgeReady,
      sdcardMounted: sdcardMounted,
      useSystemProxy: useSystemProxy,
      installedToolkits: installedToolkits ?? this.installedToolkits,
      toolkitInventoryComplete: toolkitInventoryComplete ?? this.toolkitInventoryComplete,
      deviceAbi: deviceAbi,
      sdkInt: sdkInt,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is NativeRuntimeStatus &&
        other.initialized == initialized &&
        other.containerExtracted == containerExtracted &&
        other.slotExtracted == slotExtracted &&
        other.slotAvailabilityKnown == slotAvailabilityKnown &&
        other.engineState == engineState &&
        other.engineRunning == engineRunning &&
        other.engineError == engineError &&
        other.localSetupState == localSetupState &&
        other.minimumLocalOsMajor == minimumLocalOsMajor &&
        other.activeSlot == activeSlot &&
        other.lkgSlot == lkgSlot &&
        other.canRollback == canRollback &&
        other.dshVersion == dshVersion &&
        other.dshBootstrapVersion == dshBootstrapVersion &&
        other.dshPrevVersion == dshPrevVersion &&
        other.bridgeVersion == bridgeVersion &&
        other.localBridgeState == localBridgeState &&
        other.localBridgeInstalledVersion == localBridgeInstalledVersion &&
        other.localBridgeArchiveSha256 == localBridgeArchiveSha256 &&
        other.containerVersion == containerVersion &&
        other.executorMode == executorMode &&
        other.configuredExecutorMode == configuredExecutorMode &&
        other.ishAvailable == ishAvailable &&
        other.hasTawcroot == hasTawcroot &&
        other.hasProot == hasProot &&
        other.hasBundledAssets == hasBundledAssets &&
        other.hasBundledRuntimePayloads == hasBundledRuntimePayloads &&
        other.runtimeDelivery == runtimeDelivery &&
        other.runtimeReleaseTag == runtimeReleaseTag &&
        other.runtimeTotalBytes == runtimeTotalBytes &&
        other._reportedDownloadBytes == _reportedDownloadBytes &&
        other.hasPartialDownload == hasPartialDownload &&
        other.isMeteredNetwork == isMeteredNetwork &&
        other.customRuntimeMirrorUrl == customRuntimeMirrorUrl &&
        other.bootstrapActive == bootstrapActive &&
        other.homePath == homePath &&
        other.homeSizeKb == homeSizeKb &&
        other.bridgeSocketPath == bridgeSocketPath &&
        other.bridgeHttpUrl == bridgeHttpUrl &&
        other.dshWebUrl == dshWebUrl &&
        other.bridgeToken == bridgeToken &&
        other.phoneSocketPath == phoneSocketPath &&
        other.droidSocketPath == droidSocketPath &&
        other.udsReady == udsReady &&
        other.bridgeReady == bridgeReady &&
        other.sdcardMounted == sdcardMounted &&
        other.useSystemProxy == useSystemProxy &&
        other.deviceAbi == deviceAbi &&
        other.sdkInt == sdkInt &&
        other.toolkitInventoryComplete == toolkitInventoryComplete &&
        listEquals(other.installedToolkits, installedToolkits);
  }

  @override
  int get hashCode => Object.hashAll([
        initialized,
        containerExtracted,
        slotExtracted,
        slotAvailabilityKnown,
        engineState,
        engineRunning,
        engineError,
        localSetupState,
        minimumLocalOsMajor,
        activeSlot,
        lkgSlot,
        canRollback,
        dshVersion,
        dshBootstrapVersion,
        dshPrevVersion,
        bridgeVersion,
        localBridgeState,
        localBridgeInstalledVersion,
        localBridgeArchiveSha256,
        containerVersion,
        executorMode,
        configuredExecutorMode,
        ishAvailable,
        hasTawcroot,
        hasProot,
        hasBundledAssets,
        hasBundledRuntimePayloads,
        runtimeDelivery,
        runtimeReleaseTag,
        runtimeTotalBytes,
        _reportedDownloadBytes,
        hasPartialDownload,
        isMeteredNetwork,
        customRuntimeMirrorUrl,
        bootstrapActive,
        homePath,
        homeSizeKb,
        bridgeSocketPath,
        bridgeHttpUrl,
        dshWebUrl,
        bridgeToken,
        phoneSocketPath,
        droidSocketPath,
        udsReady,
        bridgeReady,
        sdcardMounted,
        useSystemProxy,
        deviceAbi,
        sdkInt,
        toolkitInventoryComplete,
        Object.hashAll(installedToolkits),
      ]);
}

@immutable
class NativePermissionsStatus {
  const NativePermissionsStatus({
    this.accessibilityEnabled = false,
    this.accessibilitySettingEnabled = false,
    this.accessibilitySystemBound = false,
    this.overlayGranted = false,
    this.allFilesGranted = false,
    this.batteryOptIgnored = false,
    this.backgroundRestricted = false,
    this.engineServiceActive = false,
    this.notificationsGranted = true,
    this.microphoneGranted = false,
    this.cameraGranted = false,
    this.speechGranted = false,
    this.photosGranted = false,
    this.shizukuInstalled = false,
    this.shizukuRunning = false,
    this.shizukuAuthorized = false,
    this.shizukuHealthy = false,
    this.shizukuUid = -1,
    this.writeSecureSettingsGranted = false,
    this.adbPrivilegeReady = false,
    this.activePrivilegeChannel = 'none',
    this.sdkInt = 34,
  });

  factory NativePermissionsStatus.fromMap(Map<Object?, Object?> m) {
    final running = m['accessibilityEnabled'] == true;
    final shizukuAuth = m['shizukuAuthorized'] == true;
    final shizukuHealthy = m.containsKey('shizukuHealthy')
        ? m['shizukuHealthy'] == true
        : shizukuAuth;
    final shizukuReady = shizukuAuth && shizukuHealthy;
    final privChannel = m['activePrivilegeChannel']?.toString() ?? (shizukuReady ? 'shizuku' : 'none');
    final adbReady = m.containsKey('adbPrivilegeReady')
        ? m['adbPrivilegeReady'] == true
        : (shizukuReady || privChannel != 'none');
    return NativePermissionsStatus(
      accessibilityEnabled: running,
      accessibilitySettingEnabled: m['accessibilitySettingEnabled'] == true || running,
      accessibilitySystemBound: m['accessibilitySystemBound'] == true || running,
      overlayGranted: m['overlayGranted'] == true,
      allFilesGranted: m['allFilesGranted'] == true,
      batteryOptIgnored: m['batteryOptIgnored'] == true,
      backgroundRestricted: m['backgroundRestricted'] == true,
      engineServiceActive: m['engineServiceActive'] == true,
      notificationsGranted: m.containsKey('notificationsGranted')
          ? m['notificationsGranted'] != false
          : m['notifications'] != false,
      microphoneGranted: m['microphoneGranted'] == true || m['microphone'] == true,
      cameraGranted: m['cameraGranted'] == true || m['camera'] == true,
      speechGranted: m['speechGranted'] == true || m['speech'] == true,
      photosGranted: m['photosGranted'] == true || m['storage'] == true || m['allFilesGranted'] == true,
      shizukuInstalled: m['shizukuInstalled'] == true,
      shizukuRunning: m['shizukuRunning'] == true || shizukuAuth,
      shizukuAuthorized: shizukuAuth,
      shizukuHealthy: shizukuHealthy,
      shizukuUid: (m['shizukuUid'] as num?)?.toInt() ?? -1,
      writeSecureSettingsGranted: m['writeSecureSettingsGranted'] == true,
      adbPrivilegeReady: adbReady,
      activePrivilegeChannel: privChannel,
      sdkInt: (m['sdkInt'] as num?)?.toInt() ?? 34,
    );
  }

  final bool accessibilityEnabled;
  final bool accessibilitySettingEnabled;
  final bool accessibilitySystemBound;
  final bool overlayGranted;
  final bool allFilesGranted;
  final bool batteryOptIgnored;
  final bool backgroundRestricted;
  final bool engineServiceActive;
  final bool notificationsGranted;
  final bool microphoneGranted;
  final bool cameraGranted;
  final bool speechGranted;
  final bool photosGranted;
  final bool shizukuInstalled;
  final bool shizukuRunning;
  final bool shizukuAuthorized;
  final bool shizukuHealthy;
  final int shizukuUid;
  final bool writeSecureSettingsGranted;
  final bool adbPrivilegeReady;
  final String activePrivilegeChannel;
  final int sdkInt;

  /// True when Android Settings toggle is ON, but OEM battery/restricted settings or
  /// a previous process kill/update put `GrassBagAccessibilityService` into crashed/unbound state.
  bool get accessibilityNeedsRetoggle => accessibilitySettingEnabled && !accessibilityEnabled;

  int get grantedCoreCount =>
      (accessibilityEnabled ? 1 : 0) +
      (overlayGranted ? 1 : 0) +
      (batteryOptIgnored ? 1 : 0) +
      (allFilesGranted ? 1 : 0) +
      (notificationsGranted ? 1 : 0) +
      (microphoneGranted ? 1 : 0);

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is NativePermissionsStatus &&
        other.accessibilityEnabled == accessibilityEnabled &&
        other.accessibilitySettingEnabled == accessibilitySettingEnabled &&
        other.accessibilitySystemBound == accessibilitySystemBound &&
        other.overlayGranted == overlayGranted &&
        other.allFilesGranted == allFilesGranted &&
        other.batteryOptIgnored == batteryOptIgnored &&
        other.backgroundRestricted == backgroundRestricted &&
        other.engineServiceActive == engineServiceActive &&
        other.notificationsGranted == notificationsGranted &&
        other.microphoneGranted == microphoneGranted &&
        other.cameraGranted == cameraGranted &&
        other.speechGranted == speechGranted &&
        other.photosGranted == photosGranted &&
        other.shizukuInstalled == shizukuInstalled &&
        other.shizukuRunning == shizukuRunning &&
        other.shizukuAuthorized == shizukuAuthorized &&
        other.shizukuHealthy == shizukuHealthy &&
        other.shizukuUid == shizukuUid &&
        other.writeSecureSettingsGranted == writeSecureSettingsGranted &&
        other.adbPrivilegeReady == adbPrivilegeReady &&
        other.activePrivilegeChannel == activePrivilegeChannel &&
        other.sdkInt == sdkInt;
  }

  @override
  int get hashCode => Object.hashAll([
        accessibilityEnabled,
        accessibilitySettingEnabled,
        accessibilitySystemBound,
        overlayGranted,
        allFilesGranted,
        batteryOptIgnored,
        backgroundRestricted,
        engineServiceActive,
        notificationsGranted,
        microphoneGranted,
        cameraGranted,
        speechGranted,
        photosGranted,
        shizukuInstalled,
        shizukuRunning,
        shizukuAuthorized,
        shizukuHealthy,
        shizukuUid,
        writeSecureSettingsGranted,
        adbPrivilegeReady,
        activePrivilegeChannel,
        sdkInt,
      ]);
}

@immutable
class NativeAdbPrivilegeStatus {
  const NativeAdbPrivilegeStatus({
    this.sdkInt = 35,
    this.wirelessPairingSupported = true,
    this.developerOptionsEnabled = false,
    this.containerExtracted = false,
    this.containerAdbReady = false,
    this.hasSavedKeypair = false,
    this.writeSecureSettingsGranted = false,
    this.sdk37ShizukuAppListBug = false,
    this.shizukuInstalled = false,
    this.shizukuRunning = false,
    this.shizukuAuthorized = false,
    this.shizukuHealthy = false,
    this.shizukuShellHealthy = false,
    this.shizukuUid = -1,
    this.shizukuPrivilegeMode = '',
    this.pairingModeActive = false,
    this.pairingBusy = false,
    this.grantAllBusy = false,
    this.discoveredPairingHost = '',
    this.discoveredPairingPort = 0,
    this.discoveredConnectHost = '',
    this.discoveredConnectPort = 0,
    this.adbConnected = false,
    this.connectedAdbSerial = '',
    this.privilegeReady = false,
    this.activeChannel = 'none',
    this.lastMessage = '',
    this.lastError,
  });

  factory NativeAdbPrivilegeStatus.fromMap(Map<Object?, Object?> m) {
    final parsedSdk = (m['sdkInt'] as num?)?.toInt() ?? 35;
    final shizukuInst = m['shizukuInstalled'] == true;
    final shizukuAuth = m['shizukuAuthorized'] == true;
    final shizukuHealthy = m.containsKey('shizukuHealthy')
        ? m['shizukuHealthy'] == true
        : shizukuAuth;
    final shizukuShellHealthy = m.containsKey('shizukuShellHealthy')
        ? m['shizukuShellHealthy'] == true
        : shizukuHealthy;
    final shizukuReady = shizukuAuth && shizukuHealthy;
    final adbConn = m['adbConnected'] == true;
    final channel = m['activeChannel']?.toString() ??
        (shizukuReady ? 'shizuku' : (adbConn ? 'wireless_adb' : 'none'));
    final privReady = m.containsKey('privilegeReady')
        ? m['privilegeReady'] == true
        : (shizukuReady || adbConn);
    final rawErr = m['lastError']?.toString().trim();
    return NativeAdbPrivilegeStatus(
      sdkInt: parsedSdk,
      wirelessPairingSupported: m['wirelessPairingSupported'] != false,
      developerOptionsEnabled: m['developerOptionsEnabled'] == true,
      containerExtracted: m['containerExtracted'] == true,
      containerAdbReady: m['containerAdbReady'] == true,
      hasSavedKeypair: m['hasSavedKeypair'] == true,
      writeSecureSettingsGranted: m['writeSecureSettingsGranted'] == true,
      sdk37ShizukuAppListBug:
          m['sdk37ShizukuAppListBug'] == true || (parsedSdk >= 37 && shizukuInst),
      shizukuInstalled: shizukuInst,
      shizukuRunning: m['shizukuRunning'] == true || shizukuAuth,
      shizukuAuthorized: shizukuAuth,
      shizukuHealthy: shizukuHealthy,
      shizukuShellHealthy: shizukuShellHealthy,
      shizukuUid: (m['shizukuUid'] as num?)?.toInt() ?? -1,
      shizukuPrivilegeMode: m['shizukuPrivilegeMode']?.toString() ?? '',
      pairingModeActive: m['pairingModeActive'] == true,
      pairingBusy: m['pairingBusy'] == true,
      grantAllBusy: m['grantAllBusy'] == true,
      discoveredPairingHost: m['discoveredPairingHost']?.toString() ?? '',
      discoveredPairingPort: (m['discoveredPairingPort'] as num?)?.toInt() ?? 0,
      discoveredConnectHost: m['discoveredConnectHost']?.toString() ?? '',
      discoveredConnectPort: (m['discoveredConnectPort'] as num?)?.toInt() ?? 0,
      adbConnected: adbConn,
      connectedAdbSerial: m['connectedAdbSerial']?.toString() ?? '',
      privilegeReady: privReady,
      activeChannel: channel,
      lastMessage: m['lastMessage']?.toString() ?? '',
      lastError: (rawErr != null && rawErr.isNotEmpty) ? rawErr : null,
    );
  }

  final int sdkInt;
  final bool wirelessPairingSupported;
  final bool developerOptionsEnabled;
  final bool containerExtracted;
  final bool containerAdbReady;
  final bool hasSavedKeypair;
  final bool writeSecureSettingsGranted;
  final bool sdk37ShizukuAppListBug;
  final bool shizukuInstalled;
  final bool shizukuRunning;
  final bool shizukuAuthorized;
  final bool shizukuHealthy;
  final bool shizukuShellHealthy;
  final int shizukuUid;
  final String shizukuPrivilegeMode;
  final bool pairingModeActive;
  final bool pairingBusy;
  final bool grantAllBusy;
  final String discoveredPairingHost;
  final int discoveredPairingPort;
  final String discoveredConnectHost;
  final int discoveredConnectPort;
  final bool adbConnected;
  final String connectedAdbSerial;
  final bool privilegeReady;
  final String activeChannel;
  final String lastMessage;
  final String? lastError;

  bool get shizukuReady => shizukuAuthorized && shizukuHealthy;
  bool get shizukuUnhealthy => shizukuAuthorized && !shizukuHealthy;

  String get activeChannelShortLabel => switch (activeChannel) {
        'shizuku' => 'Shizuku',
        'wireless_adb' => '本机无线 ADB',
        'secure_settings' => '本机安全权限',
        _ => writeSecureSettingsGranted ? '本机安全权限' : 'ADB',
      };

  String get activeChannelDetailLabel {
    if (shizukuReady) {
      return shizukuUid == 0 ? 'Shizuku (Root 权限)' : 'Shizuku (ADB Shell)';
    }
    if (adbConnected) {
      return connectedAdbSerial.isNotEmpty
          ? '无线 ADB ($connectedAdbSerial)'
          : '本机无线 ADB';
    }
    if (shizukuUnhealthy) {
      return 'Shizuku (服务无响应)';
    }
    if (writeSecureSettingsGranted) {
      return '本机持久化安全权限';
    }
    return '未授权';
  }

  NativeAdbPrivilegeStatus copyWith({
    bool? pairingModeActive,
    bool? pairingBusy,
    bool? grantAllBusy,
    String? lastMessage,
    String? lastError,
    bool clearLastError = false,
  }) {
    return NativeAdbPrivilegeStatus(
      sdkInt: sdkInt,
      wirelessPairingSupported: wirelessPairingSupported,
      developerOptionsEnabled: developerOptionsEnabled,
      containerExtracted: containerExtracted,
      containerAdbReady: containerAdbReady,
      hasSavedKeypair: hasSavedKeypair,
      writeSecureSettingsGranted: writeSecureSettingsGranted,
      sdk37ShizukuAppListBug: sdk37ShizukuAppListBug,
      shizukuInstalled: shizukuInstalled,
      shizukuRunning: shizukuRunning,
      shizukuAuthorized: shizukuAuthorized,
      shizukuHealthy: shizukuHealthy,
      shizukuShellHealthy: shizukuShellHealthy,
      shizukuUid: shizukuUid,
      shizukuPrivilegeMode: shizukuPrivilegeMode,
      pairingModeActive: pairingModeActive ?? this.pairingModeActive,
      pairingBusy: pairingBusy ?? this.pairingBusy,
      grantAllBusy: grantAllBusy ?? this.grantAllBusy,
      discoveredPairingHost: discoveredPairingHost,
      discoveredPairingPort: discoveredPairingPort,
      discoveredConnectHost: discoveredConnectHost,
      discoveredConnectPort: discoveredConnectPort,
      adbConnected: adbConnected,
      connectedAdbSerial: connectedAdbSerial,
      privilegeReady: privilegeReady,
      activeChannel: activeChannel,
      lastMessage: lastMessage ?? this.lastMessage,
      lastError: clearLastError ? null : (lastError ?? this.lastError),
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is NativeAdbPrivilegeStatus &&
        other.sdkInt == sdkInt &&
        other.wirelessPairingSupported == wirelessPairingSupported &&
        other.developerOptionsEnabled == developerOptionsEnabled &&
        other.containerExtracted == containerExtracted &&
        other.containerAdbReady == containerAdbReady &&
        other.hasSavedKeypair == hasSavedKeypair &&
        other.writeSecureSettingsGranted == writeSecureSettingsGranted &&
        other.sdk37ShizukuAppListBug == sdk37ShizukuAppListBug &&
        other.shizukuInstalled == shizukuInstalled &&
        other.shizukuRunning == shizukuRunning &&
        other.shizukuAuthorized == shizukuAuthorized &&
        other.shizukuHealthy == shizukuHealthy &&
        other.shizukuShellHealthy == shizukuShellHealthy &&
        other.shizukuUid == shizukuUid &&
        other.shizukuPrivilegeMode == shizukuPrivilegeMode &&
        other.pairingModeActive == pairingModeActive &&
        other.pairingBusy == pairingBusy &&
        other.grantAllBusy == grantAllBusy &&
        other.discoveredPairingHost == discoveredPairingHost &&
        other.discoveredPairingPort == discoveredPairingPort &&
        other.discoveredConnectHost == discoveredConnectHost &&
        other.discoveredConnectPort == discoveredConnectPort &&
        other.adbConnected == adbConnected &&
        other.connectedAdbSerial == connectedAdbSerial &&
        other.privilegeReady == privilegeReady &&
        other.activeChannel == activeChannel &&
        other.lastMessage == lastMessage &&
        other.lastError == lastError;
  }

  @override
  int get hashCode => Object.hashAll([
        sdkInt,
        wirelessPairingSupported,
        developerOptionsEnabled,
        containerExtracted,
        containerAdbReady,
        hasSavedKeypair,
        writeSecureSettingsGranted,
        sdk37ShizukuAppListBug,
        shizukuInstalled,
        shizukuRunning,
        shizukuAuthorized,
        shizukuHealthy,
        shizukuShellHealthy,
        shizukuUid,
        shizukuPrivilegeMode,
        pairingModeActive,
        pairingBusy,
        grantAllBusy,
        discoveredPairingHost,
        discoveredPairingPort,
        discoveredConnectHost,
        discoveredConnectPort,
        adbConnected,
        connectedAdbSerial,
        privilegeReady,
        activeChannel,
        lastMessage,
        lastError,
      ]);
}

@immutable
class PickedAttachment {
  const PickedAttachment({
    required this.name,
    required this.mimeType,
    required this.size,
    required this.bytes,
    this.error,
  });

  final String name;
  final String mimeType;
  final int size;
  final Uint8List bytes;
  final String? error;
}

/// Incoming `.scripting` / `.zip` / `.tsx` file or `scripting://` deep-link payload delivered
/// from macOS Finder/URL, iOS Files/AirDrop/URL, Android VIEW/SEND intent, or Web query params.
@immutable
class IncomingScriptingPayload {
  const IncomingScriptingPayload({
    required this.kind,
    this.uri = '',
    this.name = '',
    this.bytes,
  });

  /// `'url'` | `'file'`
  final String kind;
  final String uri;
  final String name;
  final Uint8List? bytes;

  bool get isFile => kind == 'file' && bytes != null && bytes!.isNotEmpty;
  bool get isUrl => kind == 'url' && uri.trim().isNotEmpty;
}

@immutable
class DiscoveredLanHost {
  const DiscoveredLanHost({
    required this.name,
    required this.address,
    required this.latencyMs,
    this.isDsh = false,
    this.dshVersion,
    this.hasGbridge = false,
    this.requiresAuth = false,
    this.surface,
  });

  final String name;
  final String address;
  final int latencyMs;
  final bool isDsh;
  final String? dshVersion;
  final bool hasGbridge;
  final bool requiresAuth;
  final String? surface;

  bool get isDesktop => surface == 'desktop';

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is DiscoveredLanHost &&
        other.name == name &&
        other.address == address &&
        other.latencyMs == latencyMs &&
        other.isDsh == isDsh &&
        other.dshVersion == dshVersion &&
        other.hasGbridge == hasGbridge &&
        other.requiresAuth == requiresAuth &&
        other.surface == surface;
  }

  @override
  int get hashCode =>
      Object.hash(name, address, latencyMs, isDsh, dshVersion, hasGbridge, requiresAuth, surface);
}

@immutable
class NativeEvent {
  const NativeEvent(this.type, this.data);
  final String type;
  final Map<String, dynamic> data;
}

/// Unified platform bridge to Android Kotlin `GrassBagBridgePlugin`.
/// Gracefully degrades to safe no-ops on Web, macOS, and headless widget tests.
class GrassBagNativeBridge {
  GrassBagNativeBridge._();
  static final GrassBagNativeBridge instance = GrassBagNativeBridge._();

  static const _method = MethodChannel('dev.grassbag/native');
  static const _event = EventChannel('dev.grassbag/native_events');

  bool _pluginVerified = false;

  bool get isAndroidNative => !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  bool get isIosNative => !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;
  bool get isMacOsNative => !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;
  bool get isAppleNative => isIosNative || isMacOsNative;
  bool get hasNativeChannel => isAndroidNative || isAppleNative;
  bool get supportsAndroidContainer => isAndroidNative;
  bool get supportsMobileContainer => isAndroidNative || isIosNative;
  bool get supportsManagedLocalEngine => isAndroidNative || isIosNative || isMacOsNative;
  bool get supportsLocalDshHost => isAndroidNative || isIosNative || isMacOsNative || kIsWeb;
  bool get supportsInAppSelfUpdate => isAndroidNative;
  bool get isPluginVerified => _pluginVerified;
  bool get isPluginAvailable => hasNativeChannel || _pluginVerified;

  Stream<NativeEvent>? _eventStream;

  static bool get _hasServicesBinding {
    try {
      ServicesBinding.instance;
      return true;
    } catch (_) {
      return false;
    }
  }

  Stream<NativeEvent> get events {
    if (!hasNativeChannel || !_hasServicesBinding) return const Stream<NativeEvent>.empty();
    return _eventStream ??= _event.receiveBroadcastStream().map((raw) {
      if (raw is Map) {
        final type = raw['type']?.toString() ?? '';
        final rawData = raw['data'];
        final map = <String, dynamic>{};
        if (rawData is Map) {
          for (final entry in rawData.entries) {
            map[entry.key.toString()] = entry.value;
          }
        }
        return NativeEvent(type, map);
      }
      return const NativeEvent('unknown', {});
    }).handleError((Object _) {
      // Keep the shared broadcast stream attached across transient EventChannel errors;
      // explicit teardown uses `resetEventStream()`.
    });
  }

  void resetEventStream() {
    _eventStream = null;
  }

  Future<T?> _safeInvoke<T>(String method, [Map<String, dynamic>? args]) async {
    if (!hasNativeChannel) return null;
    try {
      final res = await _method.invokeMethod<T>(method, args);
      if (res != null) _pluginVerified = true;
      return res;
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, dynamic>> _safeInvokeMap(
    String method, [
    Map<String, dynamic>? args,
    String? unavailableError,
  ]) async {
    if (!hasNativeChannel) {
      return {
        'ok': false,
        if (unavailableError != null) 'error': unavailableError,
      };
    }
    try {
      final res = await _method.invokeMethod<Map<Object?, Object?>>(method, args);
      if (res != null) {
        _pluginVerified = true;
        return res.map((k, v) => MapEntry(k.toString(), v));
      }
      return const {'ok': false, 'error': '本机通道返回空结果'};
    } on PlatformException catch (e) {
      return {
        'ok': false,
        'code': e.code,
        'error': e.message?.trim().isNotEmpty == true ? e.message!.trim() : e.code,
      };
    } catch (e) {
      return {'ok': false, 'error': e.toString()};
    }
  }

  // Runtime & A/B Slots
  Future<NativeRuntimeStatus?> getRuntimeStatus({bool forBootstrap = false, bool forRebuild = false}) async {
    final res = await _safeInvoke<Map<Object?, Object?>>(
      'runtime.status',
      forRebuild ? {'forRebuild': true} : null,
    );
    if (res == null) return null;
    if (!forBootstrap && !forRebuild) return NativeRuntimeStatus.fromMap(res);
    // An error envelope is not an unmetered status. Older runtimes may omit
    // the size; if a download is possible we still need an actual network flag.
    if (res.isEmpty || res['ok'] == false || res['error'] != null) return null;
    for (final key in ['runtimeTotalBytes', 'runtimeDownloadBytes']) {
      final bytes = res[key];
      if (bytes != null && (bytes is! int || bytes < 0)) return null;
    }
    if (forRebuild) {
      // A legacy runtime can ignore forRebuild and return a normal zero-byte
      // startup estimate. Require the native quote for the actual operation.
      final token = res['rebuildToken'];
      final total = res['runtimeTotalBytes'];
      final remaining = res['runtimeDownloadBytes'];
      final delivery = res['runtimeDelivery'];
      if (token is! String || !RegExp(r'^[a-f0-9]{64}$').hasMatch(token) ||
          total is! int || remaining is! int || remaining > total ||
          res['hasBundledRuntimePayloads'] != (total == 0) ||
          res['hasPartialDownload'] != (remaining < total) ||
          !const {'bundled', 'verified-cache', 'remote'}.contains(delivery) ||
          (delivery == 'bundled') != (total == 0) ||
          (delivery != 'remote' && (remaining != 0 || res['isMeteredNetwork'] != false)) ||
          res['isMeteredNetwork'] is! bool || res['bootstrapActive'] is! bool) {
        return null;
      }
    }
    try {
      final status = NativeRuntimeStatus.fromMap(res);
      if (status.bootstrapMayDownload && res['isMeteredNetwork'] is! bool) return null;
      return status;
    } on TypeError {
      return null;
    }
  }

  Future<Map<String, dynamic>> bootstrapRuntime() => _safeInvokeMap('runtime.bootstrap');

  Future<Map<String, dynamic>> cancelRuntimeBootstrap() => _safeInvokeMap('runtime.cancelBootstrap');

  Future<Map<String, dynamic>> setRuntimeMirrorUrl(String url) =>
      _safeInvokeMap('runtime.setRuntimeMirror', {'url': url});

  Future<Map<String, dynamic>> startLocalEngine() => _safeInvokeMap('runtime.startEngine');

  Future<Map<String, dynamic>> stopLocalEngine() => _safeInvokeMap('runtime.stopEngine');

  Future<Map<String, dynamic>> restartLocalEngine() => _safeInvokeMap('runtime.restartEngine');

  Future<Map<String, dynamic>> ensureLocalEngineHealthy({
    String trigger = 'flutter',
    bool allowRestart = true,
  }) =>
      _safeInvokeMap('runtime.ensureHealthy', {
        'trigger': trigger,
        'allowRestart': allowRestart,
      });

  Future<Map<String, dynamic>> enableLocalWebUi() => _safeInvokeMap('runtime.enableLocalWebUi');

  Future<Map<String, dynamic>> cleanRuntimeCache() => _safeInvokeMap('runtime.cleanCache');

  Future<Map<String, dynamic>> rebuildContainer(String token) =>
      _safeInvokeMap('runtime.rebuildContainer', {'rebuildToken': token});

  Future<List<String>> getEngineLogs() async {
    final res = await _safeInvoke<List<Object?>>('runtime.engineLogs');
    if (res == null) return const [];
    return res.map((e) => e?.toString() ?? '').toList(growable: false);
  }

  Future<Map<String, dynamic>> upgradeAbSlot({
    required String version,
    String? remoteUrl,
    String? expectedSha256,
  }) =>
      _safeInvokeMap('runtime.upgradeAb', {
        'version': version,
        if (remoteUrl != null) 'remoteUrl': remoteUrl,
        if (expectedSha256 != null && expectedSha256.trim().isNotEmpty)
          'expectedSha256': expectedSha256.trim().toLowerCase(),
      });

  Future<Map<String, dynamic>> rollbackLkg() => _safeInvokeMap('runtime.rollback');

  Future<NativeRuntimeStatus?> setExecutorMode(String mode) async {
    final res = await _safeInvoke<Object?>('runtime.setExecutor', {'mode': mode});
    if (res is Map) {
      final statusMap = res['status'];
      if (statusMap is Map) {
        return NativeRuntimeStatus.fromMap(statusMap);
      }
      if (res.containsKey('configuredExecutorMode')) {
        return NativeRuntimeStatus.fromMap(res);
      }
    }
    return null;
  }

  Future<void> setSdcardMounted(bool enabled) async {
    await _safeInvoke<Object?>('runtime.setSdcardMounted', {'enabled': enabled});
  }

  Future<void> setSystemProxy(bool enabled) async {
    await _safeInvoke<Object?>('runtime.setSystemProxy', {'enabled': enabled});
  }

  Future<Map<String, dynamic>> installToolkit(String id, List<String> packages) =>
      _safeInvokeMap(
        'runtime.installToolkit',
        {'id': id, 'packages': packages},
        '仅移动端本机 Linux 容器支持在线安装工具链',
      );

  Future<Map<String, dynamic>> exportEncryptedBackup(String passphrase) =>
      _safeInvokeMap(
        'runtime.exportBackup',
        {'passphrase': passphrase},
        '仅移动端原生容器环境支持加密归档导出',
      );

  Future<Map<String, dynamic>> listEncryptedBackups() =>
      _safeInvokeMap(
        'runtime.listBackups',
        null,
        '仅移动端原生容器环境支持管理本机加密备份',
      );

  Future<Map<String, dynamic>> previewEncryptedBackup(String path, String passphrase) =>
      _safeInvokeMap(
        'runtime.previewBackup',
        {'path': path, 'passphrase': passphrase},
        '仅移动端原生容器环境支持校验加密备份',
      );

  Future<Map<String, dynamic>> restoreEncryptedBackup(String path, String passphrase) =>
      _safeInvokeMap(
        'runtime.restoreBackup',
        {'path': path, 'passphrase': passphrase},
        '仅移动端原生容器环境支持恢复加密备份',
      );

  Future<bool> shareBackupFile(String path, String filename) async {
    return (await _safeInvoke<bool>('runtime.shareBackupFile', {
          'path': path,
          'filename': filename,
        })) ==
        true;
  }

  // Real local Android shell sessions for xterm
  Future<Map<String, dynamic>> startLocalShellDetailed(
    String tabId, {
    String? cwd,
    int? cols,
    int? rows,
  }) async {
    final res = await _safeInvoke<Map<Object?, Object?>>('term.start', {
      'tabId': tabId,
      if (cwd != null) 'cwd': cwd,
      if (cols != null) 'cols': cols,
      if (rows != null) 'rows': rows,
    });
    if (res == null) return const {'ok': false, 'isPty': false};
    return res.map((k, v) => MapEntry(k.toString(), v));
  }

  Future<bool> startLocalShell(String tabId, {String? cwd, int? cols, int? rows}) async {
    final res = await startLocalShellDetailed(tabId, cwd: cwd, cols: cols, rows: rows);
    return res['ok'] == true;
  }

  Future<bool> writeLocalShell(String tabId, String data) async {
    return (await _safeInvoke<bool>('term.write', {'tabId': tabId, 'data': data})) == true;
  }

  Future<bool> resizeLocalShell(String tabId, int cols, int rows) async {
    return (await _safeInvoke<bool>('term.resize', {
          'tabId': tabId,
          'cols': cols,
          'rows': rows,
        })) ==
        true;
  }

  Future<bool> signalLocalShell(String tabId, String signal) async {
    return (await _safeInvoke<bool>('term.signal', {
          'tabId': tabId,
          'signal': signal,
        })) ==
        true;
  }

  Future<void> closeLocalShell(String tabId) async {
    await _safeInvoke<bool>('term.close', {'tabId': tabId});
  }

  /// When set in unit tests on simulated Android target platform, routes secret persistence
  /// through [GrassBagStorage] identically to Web / Desktop / iOS.
  @visibleForTesting
  static bool useWebSecretFallbackForTest = false;

  @visibleForTesting
  void setPluginVerifiedForTest(bool verified) {
    _pluginVerified = verified;
  }

  /// Resets all mutable singleton and test-override state so mock `MethodChannel`
  /// responses or cached `EventChannel` streams cannot leak across tests.
  @visibleForTesting
  void resetForTest() {
    _pluginVerified = false;
    _eventStream = null;
    useWebSecretFallbackForTest = false;
  }

  bool get _useWebSecretStorage => !hasNativeChannel || useWebSecretFallbackForTest;

  // Hardware Keystore / Keychain Vault (Android + iOS/iPadOS + macOS) with safe headless-test & Web fallback.
  // Security invariant: once a native plugin channel is verified (or responds/errors via PlatformException),
  // NEVER silently downgrade credentials into plaintext SharedPreferences.
  Future<bool> putSecretStrict(String key, String value) async {
    if (_useWebSecretStorage) {
      await GrassBagStorage.instance.saveWebSecret(key, value);
      return true;
    }
    bool? ok;
    var pluginMissing = false;
    var pluginErrored = false;
    if (!_hasServicesBinding) {
      pluginMissing = true;
    } else {
      try {
        ok = await _method.invokeMethod<bool>('vault.put', {'key': key, 'value': value});
        if (ok != null) {
          _pluginVerified = true;
        }
      } on MissingPluginException {
        pluginMissing = true;
      } on PlatformException {
        _pluginVerified = true;
        pluginErrored = true;
      } catch (_) {
        pluginErrored = true;
      }
    }
    if (ok == true) {
      unawaited(GrassBagStorage.instance.deleteWebSecret(key));
      return true;
    }
    if (_pluginVerified || pluginErrored || !pluginMissing) {
      if (kDebugMode) {
        final keyTag = key.contains('_') ? '${key.split('_').first}_***' : '***';
        debugPrint('[NativeBridge] vault.put failed for $keyTag; refusing plaintext fallback.');
      }
      return false;
    }
    // Only unverified headless widget/unit tests (MissingPluginException with no verified plugin)
    // may fall back to GrassBagStorage web secrets.
    await GrassBagStorage.instance.saveWebSecret(key, value);
    return true;
  }

  Future<void> putSecret(String key, String value) async {
    await putSecretStrict(key, value);
  }

  Future<String?> getSecret(String key) async {
    if (_useWebSecretStorage) {
      return GrassBagStorage.instance.loadWebSecret(key);
    }
    final nativeVal = await _safeInvoke<String>('vault.get', {'key': key});
    if (nativeVal != null) return nativeVal;
    final legacyVal = await GrassBagStorage.instance.loadWebSecret(key);
    if (legacyVal != null && legacyVal.isNotEmpty) {
      final migrated = await _safeInvoke<bool>('vault.put', {'key': key, 'value': legacyVal});
      if (migrated == true) {
        unawaited(GrassBagStorage.instance.deleteWebSecret(key));
      }
    }
    return legacyVal;
  }

  Future<void> _reconcileLegacySecrets({
    required Map<String, String> toMigrate,
    required List<String> staleLegacyKeys,
  }) async {
    for (final key in staleLegacyKeys) {
      await GrassBagStorage.instance.deleteWebSecret(key);
    }
    for (final entry in toMigrate.entries) {
      final migrated = await _safeInvoke<bool>('vault.put', {
        'key': entry.key,
        'value': entry.value,
      });
      if (migrated == true) {
        await GrassBagStorage.instance.deleteWebSecret(entry.key);
      }
    }
  }

  /// Batch-reads multiple secrets in a single platform IPC round-trip.
  Future<Map<String, String?>> getSecretsBatch(List<String> keys) async {
    final cleanKeys = keys.where((k) => k.isNotEmpty).toSet().toList(growable: false);
    if (cleanKeys.isEmpty) return const {};
    if (_useWebSecretStorage) {
      return GrassBagStorage.instance.loadWebSecretsBatch(cleanKeys);
    }
    final res = await _safeInvoke<Map<Object?, Object?>>('vault.getBatch', {'keys': cleanKeys});
    if (res != null) {
      final legacy = await GrassBagStorage.instance.loadWebSecretsBatch(cleanKeys);
      final out = <String, String?>{};
      final toMigrate = <String, String>{};
      final staleLegacyKeys = <String>[];
      for (final k in cleanKeys) {
        final nativeVal = res[k]?.toString();
        final legacyVal = legacy[k];
        if (nativeVal != null) {
          out[k] = nativeVal;
          if (legacyVal != null) {
            staleLegacyKeys.add(k);
          }
        } else {
          out[k] = legacyVal;
          if (legacyVal != null && legacyVal.isNotEmpty) {
            toMigrate[k] = legacyVal;
          }
        }
      }
      if (staleLegacyKeys.isNotEmpty || toMigrate.isNotEmpty) {
        unawaited(_reconcileLegacySecrets(
          toMigrate: toMigrate,
          staleLegacyKeys: staleLegacyKeys,
        ));
      }
      return out;
    }
    // Graceful fallback for headless tests or older mocks that only implement `vault.get`.
    final values = await Future.wait<String?>(cleanKeys.map(getSecret));
    return <String, String?>{
      for (var i = 0; i < cleanKeys.length; i++) cleanKeys[i]: values[i],
    };
  }

  Future<void> deleteSecret(String key) async {
    if (_useWebSecretStorage) {
      await GrassBagStorage.instance.deleteWebSecret(key);
      return;
    }
    await _safeInvoke<bool>('vault.delete', {'key': key});
    await GrassBagStorage.instance.deleteWebSecret(key);
  }

  // Dedicated off-SharedPreferences JSON file cache (Android + iOS/iPadOS + macOS) so large blobs never bloat cold start.
  Future<String?> readCacheJson(String name) async {
    if (!hasNativeChannel) return null;
    return _safeInvoke<String>('storage.readJson', {'name': name});
  }

  Future<bool> writeCacheJson(String name, String data) async {
    if (!hasNativeChannel) return false;
    return (await _safeInvoke<bool>('storage.writeJson', {'name': name, 'data': data})) == true;
  }

  Future<void> deleteCacheJson(String name) async {
    if (!hasNativeChannel) return;
    await _safeInvoke<bool>('storage.deleteJson', {'name': name});
  }

  // SafetyGate & Phone Control
  Future<Map<String, dynamic>?> getSafetyStatus() async {
    final res = await _safeInvoke<Map<Object?, Object?>>('safety.status');
    return res?.map((k, v) => MapEntry(k.toString(), v));
  }

  Future<bool> setSafetyPolicy(String policy) async {
    return (await _safeInvoke<bool>('safety.setPolicy', {'policy': policy})) == true;
  }

  Future<bool> setSafetyChatPermissionPreset(String preset) async {
    return (await _safeInvoke<bool>('safety.setChatPermissionPreset', {'preset': preset})) == true;
  }

  Future<bool> setSafetyConfirmHighRisk(bool enabled) async {
    return (await _safeInvoke<bool>('safety.setConfirmHighRisk', {'enabled': enabled})) == true;
  }

  Future<bool> setSafetyAutoReturn(bool enabled) async {
    return (await _safeInvoke<bool>('safety.setAutoReturn', {'enabled': enabled})) == true;
  }

  Future<bool> setSafetyShowEdgeAurora(bool enabled) async {
    return (await _safeInvoke<bool>('safety.setShowEdgeAurora', {'enabled': enabled})) == true;
  }

  Future<bool> setSafetyShowGestureFx(bool enabled) async {
    return (await _safeInvoke<bool>('safety.setShowGestureFx', {'enabled': enabled})) == true;
  }

  Future<bool> setSafetyVirtualDisplayEnabled(bool enabled) async {
    return (await _safeInvoke<bool>('safety.setVirtualDisplayEnabled', {'enabled': enabled})) ==
        true;
  }

  Future<Map<String, dynamic>> getVirtualDisplayStatus() =>
      _safeInvokeMap('virtualDisplay.status');

  Future<Map<String, dynamic>> startVirtualDisplay({bool showMonitor = true}) =>
      _safeInvokeMap('virtualDisplay.start', {'showMonitor': showMonitor});

  Future<Map<String, dynamic>> stopVirtualDisplay() =>
      _safeInvokeMap('virtualDisplay.stop');

  Future<Map<String, dynamic>> toggleVirtualDisplayMonitor({bool expand = true}) =>
      _safeInvokeMap('virtualDisplay.toggleMonitor', {'expand': expand});

  Future<bool> bringVirtualAppToMain() async {
    return (await _safeInvoke<bool>('virtualDisplay.bringToMain')) == true;
  }

  Future<bool> setPhonePaused(bool paused) async {
    return (await _safeInvoke<bool>('safety.setPaused', {'paused': paused})) == true;
  }

  Future<bool> requestPhoneTakeover({String? reason, bool expand = false}) async {
    if (!isAndroidNative) return false;
    return (await _safeInvoke<bool>('safety.requestTakeover', {
          if (reason != null && reason.trim().isNotEmpty) 'reason': reason.trim(),
          'expand': expand,
        })) ==
        true;
  }

  Future<bool> handBackPhoneControlToAi({String? note}) async {
    if (!isAndroidNative) return false;
    return (await _safeInvoke<bool>('safety.handBackToAi', {
          if (note != null && note.trim().isNotEmpty) 'note': note.trim(),
        })) ==
        true;
  }

  Future<bool> returnToGrassBagApp() async {
    return (await _safeInvoke<bool>('safety.returnToApp')) == true;
  }

  Future<bool> notifyPhoneTurnStart({String? sessionId}) async {
    if (!isAndroidNative) return false;
    return (await _safeInvoke<bool>('safety.notifyTurnStart', {
          if (sessionId != null && sessionId.isNotEmpty) 'sessionId': sessionId,
        })) ==
        true;
  }

  Future<bool> notifyPhoneTurnDone({
    String? sessionId,
    String reason = 'completed',
    String summary = '',
  }) async {
    return (await _safeInvoke<bool>('safety.notifyTurnDone', {
          if (sessionId != null && sessionId.isNotEmpty) 'sessionId': sessionId,
          'reason': reason,
          if (summary.isNotEmpty) 'summary': summary,
        })) ==
        true;
  }

  Future<Map<String, dynamic>> ensureAccessibilityAutoHeal() => _safeInvokeMap(
        'permissions.ensureAccessibilityAutoHeal',
      );

  Future<List<String>> triggerEmergencyStop() async {
    final res = await _safeInvoke<Object?>('safety.emergencyStop');
    if (res is Map) {
      final raw = res['sessionIds'];
      if (raw is List) {
        return raw
            .map((e) => e?.toString().trim() ?? '')
            .where((s) => s.isNotEmpty)
            .toList(growable: false);
      }
      final single = res['sessionId']?.toString().trim() ?? '';
      if (single.isNotEmpty) return [single];
    }
    return const [];
  }

  Future<bool> resetEmergencyStop() async {
    return (await _safeInvoke<bool>('safety.resetStop')) == true;
  }

  Future<bool> previewPhoneOverlay({String mode = 'interactive'}) async {
    return (await _safeInvoke<bool>('safety.previewOverlay', {'mode': mode})) == true;
  }

  Future<bool> ackSupplementInstruction({
    required bool accepted,
    String? feedback,
  }) async {
    if (!isAndroidNative) return false;
    return (await _safeInvoke<bool>('safety.ackSupplementInstruction', {
          'accepted': accepted,
          if (feedback != null && feedback.trim().isNotEmpty) 'feedback': feedback.trim(),
        })) ==
        true;
  }

  /// Navigates cleanly to the Android Home screen (`ACTION_MAIN` + `CATEGORY_HOME`)
  /// while keeping `MainActivity`, `FlutterEngine`, and the local Ubuntu/DSH engine
  /// hot in background. Avoids `Activity.moveTaskToBack(true)` ColorOS 15/16 Launcher
  /// transition deadlocks (where desktop icons shrink on tap but ignore clicks & long-press).
  Future<bool> moveTaskToBack() async {
    if (!isAndroidNative) return false;
    return (await _safeInvoke<bool>('app.moveTaskToBack')) == true;
  }

  Future<void> syncThemeMode(
    bool isDark, {
    int? accentPrimary,
    int? accentHi,
    int? bgSolid,
    bool followSystemTheme = false,
    String? activeHostId,
  }) async {
    await _safeInvoke<bool>('app.syncThemeMode', {
      'isDark': isDark,
      'followSystemTheme': followSystemTheme,
      if (accentPrimary != null) 'accentPrimary': accentPrimary,
      if (accentHi != null) 'accentHi': accentHi,
      if (bgSolid != null) 'bgSolid': bgSolid,
      if (activeHostId != null && activeHostId.isNotEmpty) 'activeHostId': activeHostId,
    });
  }

  Future<void> syncActiveHost(String activeHostId) async {
    if (!isAndroidNative || activeHostId.isEmpty) return;
    await _safeInvoke<bool>('app.syncActiveHost', {'activeHostId': activeHostId});
  }

  // Background Keepalive Service & Alert Notifications
  Future<bool> startKeepaliveService({
    String title = 'GrassBag 本机环境运行中',
    String text = '对话与终端后台保活通道已就绪',
    int wakeLockMs = 0,
    bool? holdWifiLock,
    bool releaseWakeLock = false,
    bool forceReleaseWakeLock = false,
  }) async {
    return (await _safeInvoke<bool>('service.start', {
          'title': title,
          'text': text,
          if (wakeLockMs > 0) 'wakeLockMs': wakeLockMs,
          if (holdWifiLock != null) 'holdWifiLock': holdWifiLock,
          if (releaseWakeLock) 'releaseWakeLock': true,
          if (forceReleaseWakeLock) 'forceReleaseWakeLock': true,
        })) ==
        true;
  }

  Future<void> stopKeepaliveService() async {
    await _safeInvoke<bool>('service.stop');
  }

  Future<void> postAlertNotification(
    String title,
    String text, {
    String? tag,
    String? kind,
    String? hostId,
    String? sessionId,
    String? interactionId,
    String? jobId,
  }) async {
    await _safeInvoke<bool>('service.notify', {
      'title': title,
      'text': text,
      if (tag != null && tag.isNotEmpty) 'tag': tag,
      if (kind != null && kind.isNotEmpty) 'kind': kind,
      if (hostId != null && hostId.isNotEmpty) 'hostId': hostId,
      if (sessionId != null && sessionId.isNotEmpty) 'sessionId': sessionId,
      if (interactionId != null && interactionId.isNotEmpty) 'interactionId': interactionId,
      if (jobId != null && jobId.isNotEmpty) 'jobId': jobId,
    });
  }

  Future<void> cancelAlertNotification(String tag) async {
    if (tag.trim().isEmpty) return;
    await _safeInvoke<bool>('service.cancelNotify', {'tag': tag.trim()});
  }

  Future<Map<String, String>?> takePendingNotification() async {
    final res = await _safeInvoke<Map<Object?, Object?>>('service.takePendingNotification');
    if (res == null || res.isEmpty) return null;
    final out = <String, String>{};
    res.forEach((k, v) {
      final key = k?.toString() ?? '';
      final val = v?.toString() ?? '';
      if (key.isNotEmpty && val.isNotEmpty) out[key] = val;
    });
    return out.isEmpty ? null : out;
  }

  /// Returns and clears any pending `grassbag://pair?...` deep link received on launch.
  Future<String?> takePendingPairLink() async {
    final res = await _safeInvoke<String>('pairing.takePendingLink');
    final trimmed = res?.trim() ?? '';
    return trimmed.isEmpty ? null : trimmed;
  }

  // System Permissions & Deep Links
  Future<NativePermissionsStatus?> getPermissionsStatus() async {
    final res = await _safeInvoke<Map<Object?, Object?>>('permissions.status');
    return res == null ? null : NativePermissionsStatus.fromMap(res);
  }

  Future<void> openPermissionSettings(String target) async {
    await _safeInvoke<bool>('permissions.openSettings', {'target': target});
  }

  Future<Map<String, dynamic>> requestRuntimePermission(String target) async {
    final res = await _safeInvoke<Map<Object?, Object?>>('permissions.requestRuntime', {
      'target': target,
    });
    if (res == null) return const {'granted': false, 'unsupported': true};
    return res.map((k, v) => MapEntry(k.toString(), v));
  }

  // Shizuku & Direct Wireless ADB Pairing / One-Tap Grant All Permissions
  Future<NativeAdbPrivilegeStatus?> getAdbPrivilegeStatus({bool forceProbe = false}) async {
    final res = await _safeInvoke<Map<Object?, Object?>>('adb.status', {
      'forceProbe': forceProbe,
    });
    return res == null ? null : NativeAdbPrivilegeStatus.fromMap(res);
  }

  Future<Map<String, dynamic>> requestShizukuPermission() => _safeInvokeMap(
        'adb.requestShizuku',
        null,
        '仅 Android 原生客户端支持 Shizuku 授权',
      );

  Future<Map<String, dynamic>> startWirelessAdbPairing() => _safeInvokeMap(
        'adb.startWirelessPairing',
        null,
        '仅 Android 11+ 原生客户端支持本机无线调试配对',
      );

  Future<Map<String, dynamic>> stopWirelessAdbPairing() => _safeInvokeMap(
        'adb.stopWirelessPairing',
      );

  Future<Map<String, dynamic>> pairWirelessAdb({
    required String code,
    String? host,
    int? port,
  }) =>
      _safeInvokeMap(
        'adb.pairWireless',
        {
          'code': code,
          if (host != null && host.trim().isNotEmpty) 'host': host.trim(),
          if (port != null && port > 0) 'port': port,
        },
        '仅 Android 11+ 原生客户端支持本机无线调试配对',
      );

  Future<Map<String, dynamic>> connectWirelessAdb({
    String? host,
    int? port,
  }) =>
      _safeInvokeMap(
        'adb.connectWireless',
        {
          if (host != null && host.trim().isNotEmpty) 'host': host.trim(),
          if (port != null && port > 0) 'port': port,
        },
        '仅 Android 原生客户端支持无线 ADB 连接',
      );

  Future<Map<String, dynamic>> disconnectWirelessAdb() => _safeInvokeMap(
        'adb.disconnectWireless',
      );

  Future<Map<String, dynamic>> execAdbPrivilegedShell(
    String command, {
    int timeoutMs = 22000,
  }) =>
      _safeInvokeMap(
        'adb.execShell',
        {'command': command, 'timeoutMs': timeoutMs},
        '仅 Android 原生客户端支持本机 ADB / Shizuku 命令执行',
      );

  Future<Map<String, dynamic>> grantAllPermissionsViaAdb() => _safeInvokeMap(
        'permissions.grantAllViaAdb',
        null,
        '仅 Android 原生客户端支持通过 ADB / Shizuku 一键开放系统权限',
      );

  // Native File / Gallery / Camera Pickers & Share
  static Uint8List _decodeBase64Isolate(String b64) {
    try {
      return base64Decode(b64);
    } catch (_) {
      return Uint8List(0);
    }
  }

  Future<Uint8List> _safeBase64DecodeAsync(String b64) async {
    if (b64.isEmpty) return Uint8List(0);
    if (b64.length > 64 * 1024) {
      return compute(_decodeBase64Isolate, b64);
    }
    return _decodeBase64Isolate(b64);
  }

  Future<PickedAttachment?> pickAttachment({String mime = '*/*'}) async {
    if (!hasNativeChannel) {
      if (kIsWeb) {
        final webPicked = await pickWebFile(accept: mime);
        if (webPicked == null) return null;
        return PickedAttachment(
          name: webPicked.name,
          mimeType: webPicked.mimeType,
          size: webPicked.bytes.length,
          bytes: webPicked.bytes,
        );
      }
      return PickedAttachment(
        name: 'file',
        mimeType: mime,
        size: 0,
        bytes: Uint8List(0),
        error: '当前桌面平台暂未挂载原生文件选择器，可直接粘贴文本内容或通过工作区 @ 引用文件',
      );
    }
    Map<Object?, Object?>? res;
    try {
      res = await _method.invokeMethod<Map<Object?, Object?>>('picker.pickFile', {'mime': mime});
      _pluginVerified = true;
    } on MissingPluginException {
      return PickedAttachment(
        name: 'file',
        mimeType: mime,
        size: 0,
        bytes: Uint8List(0),
        error: '当前运行环境暂未挂载原生文件选择器，可直接粘贴文本内容或通过工作区 @ 引用文件',
      );
    } catch (_) {
      return null;
    }
    if (res == null) return null;
    final err = res['error']?.toString();
    if (err != null && err.isNotEmpty) {
      return PickedAttachment(
        name: res['name']?.toString() ?? 'file',
        mimeType: res['mimeType']?.toString() ?? 'application/octet-stream',
        size: 0,
        bytes: Uint8List(0),
        error: err,
      );
    }
    final rawBytes = res['bytes'];
    final bytes = rawBytes is Uint8List
        ? rawBytes
        : await _safeBase64DecodeAsync(res['base64']?.toString() ?? '');
    return PickedAttachment(
      name: res['name']?.toString() ?? 'file',
      mimeType: res['mimeType']?.toString() ?? 'application/octet-stream',
      size: (res['size'] as num?)?.toInt() ?? bytes.length,
      bytes: bytes,
    );
  }

  Future<void> cancelTemporaryPhoto(String ticket) async {
    await _safeInvoke<bool>('picker.cancelTemporaryPhoto', {'ticket': ticket});
  }

  Future<PickedAttachment?> _temporaryPhoto(String? ticket) async {
    PickedAttachment unavailable([Object? reason]) => PickedAttachment(
      name: 'photo.jpg',
      mimeType: 'image/jpeg',
      size: 0,
      bytes: Uint8List(0),
      error: switch (reason) {
        'permission_denied' => '相机未授权。可在设置中开启。',
        'no_camera' => '没有可用摄像头。',
        _ => '拍照失败，请重试。',
      },
    );
    if (!isAndroidNative || ticket == null) return unavailable();
    try {
      final value = await _method.invokeMethod<Map<Object?, Object?>>(
        'picker.captureTemporaryPhoto', {'ticket': ticket},
      );
      if (value == null) return null; // explicit cancellation
      final raw = value['bytes'];
      if (value['ticket'] != ticket || raw is! Uint8List || value['error'] != null) {
        return unavailable(value['error']);
      }
      final bytes = privateCameraJpeg(raw);
      if (bytes == null) return unavailable();
      return PickedAttachment(
        name: 'photo.jpg',
        mimeType: 'image/jpeg',
        size: bytes.length,
        bytes: bytes,
      );
    } catch (_) {
      // No ordinary camera fallback, no native exception detail in chat.
      return unavailable();
    }
  }

  Future<PickedAttachment?> takePhotoAttachment({bool temporary = false, String? ticket}) async {
    if (isAndroidNative && temporary) return _temporaryPhoto(ticket);
    if (!isAndroidNative && !isIosNative) {
      return PickedAttachment(
        name: 'photo.jpg',
        mimeType: 'image/jpeg',
        size: 0,
        bytes: Uint8List(0),
        error: '当前平台暂不支持直接调起相机拍照，请直接粘贴或上传图片文件',
      );
    }
    final res = await _safeInvoke<Map<Object?, Object?>>('picker.takePhoto', {'temporary': temporary});
    if (res == null) return null;
    final err = res['error']?.toString();
    if (err != null && err.isNotEmpty) {
      return PickedAttachment(
        name: res['name']?.toString() ?? 'photo.jpg',
        mimeType: res['mimeType']?.toString() ?? 'image/jpeg',
        size: 0,
        bytes: Uint8List(0),
        error: err,
      );
    }
    final rawBytes = res['bytes'];
    final bytes = rawBytes is Uint8List
        ? rawBytes
        : await _safeBase64DecodeAsync(res['base64']?.toString() ?? '');
    return PickedAttachment(
      name: res['name']?.toString() ?? 'photo.jpg',
      mimeType: res['mimeType']?.toString() ?? 'image/jpeg',
      size: (res['size'] as num?)?.toInt() ?? bytes.length,
      bytes: bytes,
    );
  }

  Future<void> shareText(String text, {Rect? originRect, bool temporary = false}) async {
    await _safeInvoke<bool>('device.shareText', {
      'text': text,
      if (temporary) 'temporary': true,
      if (originRect != null) ...{
        'originX': originRect.left,
        'originY': originRect.top,
        'originW': originRect.width,
        'originH': originRect.height,
      },
    });
  }

  /// Requests cleanup of the platform's temporary files and native session traces.
  /// A missing, unsupported or unreadable reply is unconfirmed, not success.
  Future<bool?> clearEphemeralTempFiles({List<String> sessionIds = const []}) async {
    if (!hasNativeChannel) return null;
    final cleanIds = sessionIds.where((id) => id.trim().isNotEmpty).toList(growable: false);
    return _safeInvoke<bool>(
      'ephemeral.clearTempFiles',
      cleanIds.isEmpty ? null : <String, Object?>{'sessionIds': cleanIds},
    );
  }

  /// Opens PDF bytes with Android `PdfRenderer` or Apple `PDFKit` (zero external native libs).
  Future<({bool ok, String? docId, int pageCount, List<({int width, int height})> pages, String? error})>
      openNativePdf(Uint8List bytes) async {
    if (!hasNativeChannel || bytes.isEmpty) {
      return (ok: false, docId: null, pageCount: 0, pages: const <({int width, int height})>[], error: '当前平台不支持原生 PDF 渲染');
    }
    final res = await _safeInvoke<Map<Object?, Object?>>('pdf.open', {'bytes': bytes});
    if (res == null || res['ok'] != true) {
      return (
        ok: false,
        docId: null,
        pageCount: 0,
        pages: const <({int width, int height})>[],
        error: res?['error']?.toString() ?? '无法解析 PDF 文档',
      );
    }
    final rawPages = res['pages'];
    final pages = <({int width, int height})>[
      if (rawPages is List)
        for (final p in rawPages)
          if (p is Map)
            (
              width: (p['width'] as num?)?.toInt() ?? 595,
              height: (p['height'] as num?)?.toInt() ?? 842,
            ),
    ];
    return (
      ok: true,
      docId: res['docId']?.toString(),
      pageCount: (res['pageCount'] as num?)?.toInt() ?? pages.length,
      pages: pages,
      error: null,
    );
  }

  /// Renders a single PDF page to crisp PNG bytes via Android `PdfRenderer` or Apple `PDFKit`.
  Future<Uint8List?> renderNativePdfPage({
    required String docId,
    required int pageIndex,
    int widthPx = 1080,
  }) async {
    if (!hasNativeChannel || docId.isEmpty) return null;
    final res = await _safeInvoke<Object?>('pdf.renderPage', {
      'docId': docId,
      'pageIndex': pageIndex,
      'widthPx': widthPx,
    });
    if (res is Uint8List) return res;
    if (res is List<int>) return Uint8List.fromList(res);
    return null;
  }

  Future<void> closeNativePdf(String docId) async {
    if (!hasNativeChannel || docId.isEmpty) return;
    await _safeInvoke<bool>('pdf.close', {'docId': docId});
  }

  /// Shares or saves arbitrary bytes as a real named file via system share/save panel (or browser download on Web).
  Future<bool> shareFileBytes({
    required Uint8List bytes,
    required String filename,
    String mimeType = 'application/octet-stream',
    Rect? originRect,
    bool temporary = false,
  }) async {
    if (bytes.isEmpty) return false;
    if (!hasNativeChannel) {
      return downloadWebBytes(filename, bytes, mimeType: mimeType);
    }
    return (await _safeInvoke<bool>('device.shareFile', {
          'bytes': bytes,
          'filename': filename,
          'mimeType': mimeType,
          if (temporary) 'temporary': true,
          if (originRect != null) ...{
            'originX': originRect.left,
            'originY': originRect.top,
            'originW': originRect.width,
            'originH': originRect.height,
          },
        })) ==
        true;
  }

  /// Shares or saves UTF-8 text as a named file via system share/save panel (or browser download on Web).
  Future<bool> shareTextFile({
    required String text,
    required String filename,
    String mimeType = 'text/plain',
    Rect? originRect,
    bool temporary = false,
  }) async {
    if (!hasNativeChannel) {
      return downloadWebTextFile(filename, text);
    }
    return (await _safeInvoke<bool>('device.shareFile', {
          'text': text,
          'filename': filename,
          'mimeType': mimeType,
          if (temporary) 'temporary': true,
          if (originRect != null) ...{
            'originX': originRect.left,
            'originY': originRect.top,
            'originW': originRect.width,
            'originH': originRect.height,
          },
        })) ==
        true;
  }

  /// Saves image bytes directly into system gallery (Android MediaStore / iOS Photos / macOS NSSavePanel / Web download).
  Future<({bool ok, String? location, String? error})> saveImageBytes({
    required Uint8List bytes,
    required String filename,
    String mimeType = 'image/png',
  }) async {
    if (bytes.isEmpty) {
      return (ok: false, location: null, error: '图片内容为空');
    }
    if (!hasNativeChannel) {
      final ok = downloadWebBytes(filename, bytes, mimeType: mimeType);
      return (
        ok: ok,
        location: ok ? filename : null,
        error: ok ? null : '当前平台不支持原生相册保存',
      );
    }
    final res = await _safeInvoke<Map<Object?, Object?>>('device.saveImage', {
      'bytes': bytes,
      'filename': filename,
      'mimeType': mimeType,
    });
    if (res == null) {
      return (ok: false, location: null, error: '系统相册服务无响应');
    }
    return (
      ok: res['ok'] == true,
      location: res['location']?.toString(),
      error: res['error']?.toString(),
    );
  }

  Future<bool> openExternalUrl(String url) async {
    if (!hasNativeChannel) {
      return openUrlInNewTab(url);
    }
    return (await _safeInvoke<bool>('device.openUrl', {'url': url})) == true;
  }

  /// Opens an `http://` or `https://` URL in the platform's secure native
  /// authentication browser:
  /// - iOS / iPadOS: in-app `SFSafariViewController` (shares Safari Passkey/SSO
  ///   while keeping foreground loopback HTTP callback server 100% alive!)
  /// - Android: Chrome Custom Tabs / system browser (strict http/https check)
  /// - macOS: default system browser via `NSWorkspace.shared.open`
  Future<bool> openAuthWebBrowser(String url) async {
    final parsed = Uri.tryParse(url.trim());
    if (parsed == null ||
        (parsed.scheme != 'http' && parsed.scheme != 'https') ||
        parsed.host.trim().isEmpty) {
      return false;
    }
    if (!hasNativeChannel) {
      return openUrlInNewTab(parsed.toString());
    }
    final res = await _safeInvoke<bool>('auth.openWebBrowser', {
      'url': parsed.toString(),
    });
    if (res != null) return res;
    return openExternalUrl(parsed.toString());
  }

  /// Stream of native events emitted when the user manually dismisses an
  /// in-app authentication browser sheet (e.g. iOS `SFSafariViewController`).
  Stream<NativeEvent> get authBrowserDismissedEvents =>
      events.where((e) => e.type == 'auth.browser_dismissed');

  /// Dismisses an active in-app authentication browser sheet (iOS `SFSafariViewController`)
  /// as soon as the RFC 8252 loopback callback completes.
  Future<bool> dismissAuthWebBrowser() async {
    if (!hasNativeChannel || !isIosNative) return false;
    return (await _safeInvoke<bool>('auth.dismissWebBrowser')) == true;
  }

  /// Brings the GrassBag desktop window back to the foreground after an external
  /// browser OAuth callback completes on macOS.
  Future<bool> activateAppWindow() async {
    if (!hasNativeChannel || !isMacOsNative) return false;
    return (await _safeInvoke<bool>('auth.activateApp')) == true;
  }

  Future<List<DiscoveredLanHost>> scanLanHosts({int port = 3080}) async {
    final res = await _safeInvoke<List<Object?>>('lan.scan', {'port': port});
    if (res == null) return const [];
    return res.whereType<Map<Object?, Object?>>().map((m) {
      return DiscoveredLanHost(
        name: m['name']?.toString() ?? 'LAN Host',
        address: m['address']?.toString() ?? '',
        latencyMs: (m['latencyMs'] as num?)?.toInt() ?? 10,
        isDsh: m['isDsh'] == true,
        dshVersion: m['dshVersion']?.toString(),
        hasGbridge: m['hasGbridge'] == true,
        requiresAuth: m['requiresAuth'] == true,
        surface: m['surface']?.toString(),
      );
    }).toList(growable: false);
  }

  /// Returns all local IP addresses currently assigned to this device's network interfaces
  /// (Wi-Fi, hotspot, Ethernet, loopback) so remote hosts can strictly exclude this device.
  Future<Set<String>> getLocalDeviceIps() async {
    final res = await _safeInvoke<List<Object?>>('device.localIps');
    if (res == null) return const {'127.0.0.1', '::1', '0.0.0.0'};
    final out = <String>{'127.0.0.1', '::1', '0.0.0.0'};
    for (final item in res) {
      final clean = item?.toString().trim().toLowerCase() ?? '';
      if (clean.isNotEmpty) out.add(clean);
    }
    return out;
  }

  Future<String?> getWebViewCookies(String url) async {
    final res = await _safeInvoke<String>('webview.getCookies', {'url': url});
    if (res == null || res.trim().isEmpty) return null;
    return res.trim();
  }

  Future<bool> setWebViewCookies(String url, String cookieHeader) async {
    return (await _safeInvoke<bool>('webview.setCookies', {
          'url': url,
          'cookieHeader': cookieHeader,
        })) ==
        true;
  }

  Future<bool> clearWebViewCookies() async {
    return (await _safeInvoke<bool>('webview.clearCookies')) == true;
  }

  Future<AppPackageVersion?> getAppVersion() async {
    if (!hasNativeChannel) return null;
    final res = await _safeInvoke<Map<Object?, Object?>>('app.getVersion');
    if (res == null) return null;
    final versionName = res['versionName']?.toString().trim() ?? '';
    final buildNumber = (res['buildNumber'] as num?)?.toInt() ?? 1;
    final packageName = res['packageName']?.toString().trim() ?? 'dev.grassbag.grassbag';
    if (versionName.isEmpty) return null;
    return AppPackageVersion(
      versionName: versionName,
      buildNumber: buildNumber,
      packageName: packageName,
    );
  }

  Future<String?> getUpdatesCacheDir() async {
    if (!isAndroidNative) return null;
    final res = await _safeInvoke<String>('app.getUpdatesDir');
    if (res == null || res.trim().isEmpty) return null;
    return res.trim();
  }

  /// Triggers Android's system package installer via FileProvider after verifying SHA-256,
  /// target package name, and signing certificate match against the installed app.
  /// Returns `'started'`, `'permission_required'`, or `'error:<reason>'`.
  Future<String> installApk(String filePath, {String? expectedSha256}) async {
    if (!isAndroidNative) return 'error:unsupported_platform';
    final res = await _safeInvoke<String>('app.installApk', {
      'path': filePath,
      if (expectedSha256 != null && expectedSha256.trim().isNotEmpty)
        'expectedSha256': expectedSha256.trim().toLowerCase(),
    });
    return res ?? 'error:bridge_unavailable';
  }

  // ---------------------------------------------------------------------------
  // System Share / PROCESS_TEXT Intake, Notification Quick Actions, Speech & Thermal
  // ---------------------------------------------------------------------------
  Future<List<IncomingSharedPayload>> takePendingSharedPayloads() async {
    if (!isAndroidNative) return const [];
    final res = await _safeInvoke<List<Object?>>('share.takePending');
    if (res == null || res.isEmpty) return const [];
    final out = <IncomingSharedPayload>[];
    for (final item in res) {
      if (item is Map) {
        final parsed = await decodeIncomingSharedPayload(item);
        if (parsed != null) out.add(parsed);
      }
    }
    return out;
  }

  Future<IncomingSharedPayload?> decodeIncomingSharedPayload(Map<Object?, Object?> raw) async {
    final kind = raw['kind']?.toString() ?? 'share';
    final text = raw['text']?.toString().trim() ?? '';
    final rawFiles = raw['files'];
    final attachments = <PickedAttachment>[];
    if (rawFiles is List) {
      for (final f in rawFiles) {
        if (f is! Map) continue;
        final rawBytes = f['bytes'];
        final bytes = rawBytes is Uint8List
            ? rawBytes
            : (rawBytes is List<int>
                ? Uint8List.fromList(rawBytes)
                : await _safeBase64DecodeAsync(f['base64']?.toString() ?? ''));
        if (bytes.isEmpty) continue;
        attachments.add(
          PickedAttachment(
            name: f['name']?.toString() ?? 'shared_file',
            mimeType: f['mimeType']?.toString() ?? 'application/octet-stream',
            size: (f['size'] as num?)?.toInt() ?? bytes.length,
            bytes: bytes,
          ),
        );
      }
    }
    if (text.isEmpty && attachments.isEmpty) return null;
    return IncomingSharedPayload(kind: kind, text: text, files: attachments);
  }

  Future<List<Map<String, String>>> takePendingNotificationActions() async {
    if (!isAndroidNative) return const [];
    final res = await _safeInvoke<List<Object?>>('service.takePendingNotificationActions');
    if (res == null || res.isEmpty) return const [];
    final out = <Map<String, String>>[];
    for (final raw in res) {
      if (raw is Map) {
        final map = <String, String>{};
        raw.forEach((k, v) {
          final key = k?.toString() ?? '';
          final val = v?.toString() ?? '';
          if (key.isNotEmpty && val.isNotEmpty) map[key] = val;
        });
        if (map.isNotEmpty) out.add(map);
      }
    }
    return out;
  }

  Future<
      ({
        bool powerSaveMode,
        int thermalStatus,
        int thermalReliefLevel,
        bool shouldThrottleGlass,
      })> getPowerThermalStatus() async {
    if (!hasNativeChannel) {
      return (
        powerSaveMode: false,
        thermalStatus: 0,
        thermalReliefLevel: 0,
        shouldThrottleGlass: false,
      );
    }
    final res = await _safeInvoke<Map<Object?, Object?>>('device.powerThermalStatus');
    if (res == null) {
      return (
        powerSaveMode: false,
        thermalStatus: 0,
        thermalReliefLevel: 0,
        shouldThrottleGlass: false,
      );
    }
    final powerSave = res['powerSaveMode'] == true;
    final thermal = (res['thermalStatus'] as num?)?.toInt() ?? 0;
    final rawLevel = (res['thermalReliefLevel'] as num?)?.toInt();
    final platformTag =
        (res['platform'] ?? res['thermalScale'] ?? '').toString().trim().toLowerCase();
    final useAppleScale = platformTag == 'ios' ||
        platformTag == 'macos' ||
        platformTag == 'apple' ||
        (platformTag.isEmpty && isAppleNative);
    final int fallbackLevel;
    if (useAppleScale) {
      final byThermal = thermal.clamp(0, 3);
      fallbackLevel = byThermal >= 1 ? byThermal : (powerSave ? 1 : 0);
    } else {
      fallbackLevel = thermal >= 4
          ? 3
          : (thermal >= 3
              ? 2
              : ((powerSave || thermal >= 2) ? 1 : 0));
    }
    final reliefLevel = (rawLevel ?? fallbackLevel).clamp(0, 3);
    final throttle = reliefLevel >= 2 || res['shouldThrottleGlass'] == true;
    return (
      powerSaveMode: powerSave,
      thermalStatus: thermal,
      thermalReliefLevel: reliefLevel,
      shouldThrottleGlass: throttle,
    );
  }

  Future<bool> isNativeSpeechAvailable() async {
    if (!hasNativeChannel) return false;
    return (await _safeInvoke<bool>('speech.isAvailable')) == true;
  }

  Future<({bool ok, String? error})> startSpeechListening({String locale = ''}) async {
    if (!hasNativeChannel) return (ok: false, error: 'unsupported_platform');
    final res = await _safeInvoke<Map<Object?, Object?>>(
      'speech.startListening',
      {if (locale.isNotEmpty) 'locale': locale},
    );
    if (res == null) return (ok: false, error: 'bridge_unavailable');
    return (ok: res['ok'] == true, error: res['error']?.toString());
  }

  Future<void> stopSpeechListening() async {
    if (!hasNativeChannel) return;
    await _safeInvoke<bool>('speech.stopListening');
  }

  Future<void> cancelSpeechListening() async {
    if (!hasNativeChannel) return;
    await _safeInvoke<bool>('speech.cancelListening');
  }

  Future<({bool ok, String? error})> startWavRecording() async {
    if (!hasNativeChannel) return (ok: false, error: 'unsupported_platform');
    final res = await _safeInvoke<Map<Object?, Object?>>('speech.startWavRecording');
    if (res == null) return (ok: false, error: 'bridge_unavailable');
    return (ok: res['ok'] == true, error: res['error']?.toString());
  }

  Future<Uint8List?> stopWavRecording() async {
    if (!hasNativeChannel) return null;
    final res = await _safeInvoke<Object?>('speech.stopWavRecording');
    if (res is Uint8List) return res;
    if (res is List<int>) return Uint8List.fromList(res);
    return null;
  }

  Future<bool> speakTts(String text, {String utteranceId = 'gb-tts'}) async {
    if (text.trim().isEmpty) return false;
    if (!hasNativeChannel) {
      return kIsWeb ? webSpeakTts(text) : false;
    }
    return (await _safeInvoke<bool>('tts.speak', {
          'text': text.trim(),
          'utteranceId': utteranceId,
        })) ==
        true;
  }

  Future<void> stopTts() async {
    if (!hasNativeChannel) {
      if (kIsWeb) webStopTts();
      return;
    }
    await _safeInvoke<bool>('tts.stop');
  }

  // ---------------------------------------------------------------------------
  // Cross-Platform Native Audio Player, Location & Incoming .scripting Intake
  // (macOS / iOS / Android / Web)
  // ---------------------------------------------------------------------------

  Future<Map<String, dynamic>> playAudio(String source, {double volume = 1.0}) async {
    final clean = source.trim();
    if (clean.isEmpty) return const {'ok': false, 'error': '音频地址为空'};
    if (!hasNativeChannel) {
      if (kIsWeb) {
        final ok = webAudioPlay(clean, volume: volume);
        return {'ok': ok, if (!ok) 'error': '浏览器无法播放该音频源'};
      }
      return const {'ok': false, 'error': '当前运行环境不支持音频播放'};
    }
    return _safeInvokeMap('audio.play', {'source': clean, 'volume': volume.clamp(0.0, 1.0)});
  }

  Future<bool> pauseAudio() async {
    if (!hasNativeChannel) return kIsWeb ? webAudioPause() : false;
    return (await _safeInvoke<bool>('audio.pause')) == true;
  }

  Future<bool> resumeAudio() async {
    if (!hasNativeChannel) return kIsWeb ? webAudioResume() : false;
    return (await _safeInvoke<bool>('audio.resume')) == true;
  }

  Future<bool> stopAudio() async {
    if (!hasNativeChannel) {
      if (kIsWeb) webAudioStop();
      return true;
    }
    return (await _safeInvoke<bool>('audio.stop')) == true;
  }

  Future<bool> setAudioVolume(double volume) async {
    final clamped = volume.clamp(0.0, 1.0);
    if (!hasNativeChannel) {
      if (kIsWeb) webAudioSetVolume(clamped);
      return kIsWeb;
    }
    return (await _safeInvoke<bool>('audio.setVolume', {'volume': clamped})) == true;
  }

  Future<Map<String, Object?>> getCurrentLocation() async {
    if (!hasNativeChannel) {
      if (kIsWeb) return webGetCurrentLocation();
      return <String, Object?>{
        'available': false,
        'latitude': 0.0,
        'longitude': 0.0,
        'accuracy': 0.0,
        'timestamp': DateTime.now().millisecondsSinceEpoch,
        'message': '当前运行环境未挂载硬件定位服务',
      };
    }
    final res = await _safeInvoke<Map<Object?, Object?>>('device.getLocation');
    if (res == null) {
      return <String, Object?>{
        'available': false,
        'latitude': 0.0,
        'longitude': 0.0,
        'accuracy': 0.0,
        'timestamp': DateTime.now().millisecondsSinceEpoch,
        'message': '原生定位服务暂不可用',
      };
    }
    return res.map((k, v) => MapEntry(k.toString(), v));
  }

  Future<IncomingScriptingPayload?> decodeIncomingScriptingPayload(Map<Object?, Object?> raw) async {
    final kind = raw['kind']?.toString().trim().toLowerCase() ?? '';
    final uri = raw['uri']?.toString().trim() ?? '';
    final name = raw['name']?.toString().trim() ?? '';
    final rawBytes = raw['bytes'];
    Uint8List? bytes;
    if (rawBytes is Uint8List) {
      bytes = rawBytes;
    } else if (rawBytes is List<int>) {
      bytes = Uint8List.fromList(rawBytes);
    } else if (raw['base64'] is String && (raw['base64'] as String).isNotEmpty) {
      bytes = await _safeBase64DecodeAsync(raw['base64'] as String);
    }
    if (kind == 'file' && bytes != null && bytes.isNotEmpty) {
      return IncomingScriptingPayload(
        kind: 'file',
        uri: uri,
        name: name.isNotEmpty ? name : 'import.scripting',
        bytes: bytes,
      );
    }
    if (uri.isNotEmpty) {
      return IncomingScriptingPayload(kind: 'url', uri: uri, name: name);
    }
    return null;
  }

  /// These are application-owned launcher IPCs. Do not route URL/file imports
  /// or user-controlled event payloads through the private shortcut slot.
  Future<String> pinMiniAppHome(String key, String label) async {
    if (!isAndroidNative) return 'unsupported';
    return await _safeInvoke<String>('miniapp.pinHome',
        {'key': key, 'label': label}) ?? 'unavailable';
  }

  Future<String> pinMiniAppProgress(String key, String label, int value, int goal) async {
    if (!isAndroidNative) return 'unsupported';
    return await _safeInvoke<String>('miniapp.pinProgress',
        {'key': key, 'label': label, 'value': value, 'goal': goal}) ?? 'unavailable';
  }

  Future<bool> progressActive(String key) async =>
      isAndroidNative && await _safeInvoke<bool>('miniapp.progressActive', {'key': key}) == true;

  Future<bool> updateMiniAppProgress(String key, int value, int goal) async =>
      isAndroidNative && await _safeInvoke<bool>('miniapp.updateProgress',
          {'key': key, 'value': value, 'goal': goal}) == true;

  Future<bool> retireMiniAppProgress(String prefix) async =>
      isAndroidNative && await _safeInvoke<bool>('miniapp.retireProgress', {'prefix': prefix}) == true;

  Future<String?> takeMiniAppHome() async =>
      isAndroidNative ? await _safeInvoke<String>('miniapp.takeHome') : null;

  Future<void> retireMiniAppHome(String prefix) async {
    if (isAndroidNative) {
      await _safeInvoke<void>('miniapp.retireHome', {'prefix': prefix});
    }
  }

  Future<List<IncomingScriptingPayload>> takePendingScriptingImports() async {
    final out = <IncomingScriptingPayload>[];
    if (kIsWeb) {
      final webImport = readBrowserScriptingImportUrl();
      if (webImport != null && webImport.isNotEmpty) {
        out.add(IncomingScriptingPayload(kind: 'url', uri: webImport));
      }
      return out;
    }
    if (!hasNativeChannel) return const [];
    final res = await _safeInvoke<List<Object?>>('scripting.takePending');
    if (res == null || res.isEmpty) return const [];
    for (final item in res) {
      if (item is Map) {
        final parsed = await decodeIncomingScriptingPayload(item);
        if (parsed != null) out.add(parsed);
      }
    }
    return out;
  }

  /// Reads an image or non-plain-text binary file URI currently on the system clipboard.
  Future<PickedAttachment?> readClipboardBinaryItem() async {
    if (!hasNativeChannel) return null;
    final raw = await _safeInvoke<Map<Object?, Object?>>('clipboard.readItem');
    if (raw == null) return null;
    final rawBytes = raw['bytes'];
    final bytes = rawBytes is Uint8List
        ? rawBytes
        : (rawBytes is List<int>
            ? Uint8List.fromList(rawBytes)
            : await _safeBase64DecodeAsync(raw['base64']?.toString() ?? ''));
    if (bytes.isEmpty) return null;
    return PickedAttachment(
      name: raw['name']?.toString() ?? 'clipboard_image.png',
      mimeType: raw['mimeType']?.toString() ?? 'image/png',
      size: (raw['size'] as num?)?.toInt() ?? bytes.length,
      bytes: bytes,
    );
  }

  // ---------------------------------------------------------------------------
  // Apple Native UIKit / AppKit Menus, Alerts, Vision QR, Window Chrome & Mac Local Kernel Discovery
  // ---------------------------------------------------------------------------

  Future<String?> showAppleNativeContextMenu(Map<String, dynamic> payload) async {
    if (!isAppleNative) return null;
    return _safeInvoke<String>('ui.showContextMenu', payload);
  }

  Future<bool?> showAppleNativeConfirmDialog({
    required String title,
    required String message,
    required String cancelLabel,
    required String confirmLabel,
    required bool isDestructive,
    String? sfSymbol,
  }) async {
    if (!isAppleNative) return null;
    return _safeInvoke<bool>('ui.showConfirmDialog', {
      'title': title,
      'message': message,
      'cancelLabel': cancelLabel,
      'confirmLabel': confirmLabel,
      'isDestructive': isDestructive,
      if (sfSymbol != null && sfSymbol.isNotEmpty) 'sfSymbol': sfSymbol,
    });
  }

  Future<void> startMacWindowDrag() async {
    if (!isMacOsNative) return;
    await _safeInvoke<bool>('window.startDrag');
  }

  Future<void> zoomMacWindow() async {
    if (!isMacOsNative) return;
    await _safeInvoke<bool>('window.zoom');
  }

  Future<({bool isFullScreen, double trafficLightsWidth})?> getMacWindowStatus() async {
    if (!isMacOsNative) return null;
    final res = await _safeInvoke<Map<Object?, Object?>>('window.status');
    if (res == null) return null;
    return (
      isFullScreen: res['isFullScreen'] == true,
      trafficLightsWidth: (res['trafficLightsWidth'] as num?)?.toDouble() ?? 76.0,
    );
  }

  Future<String?> decodeQrImageBytes(Uint8List bytes) async {
    if (!hasNativeChannel || bytes.isEmpty) return null;
    final raw = await _safeInvoke<String>('qr.decodeImage', {'bytes': bytes});
    final trimmed = raw?.trim() ?? '';
    return trimmed.isEmpty ? null : trimmed;
  }

  Future<Map<String, dynamic>?> getMacHostInfo() async {
    if (!isMacOsNative) return null;
    final res = await _safeInvoke<Map<Object?, Object?>>('mac.hostInfo');
    if (res == null) return null;
    return res.map((k, v) => MapEntry(k.toString(), v));
  }

  Future<Map<String, dynamic>?> discoverLocalMacDsh() async {
    if (!isMacOsNative) return null;
    final res = await _safeInvoke<Map<Object?, Object?>>('mac.discoverLocalDsh');
    if (res == null) return null;
    return res.map((k, v) => MapEntry(k.toString(), v));
  }

  Future<Map<String, dynamic>?> getMacDshEngineCatalog() async {
    if (!isMacOsNative) return null;
    final res = await _safeInvoke<Map<Object?, Object?>>('mac.engineCatalog');
    if (res == null) return null;
    return res.map((k, v) => MapEntry(k.toString(), v));
  }

  Future<Map<String, dynamic>> installMacDshCliCore({
    AgentKernelPort? kernel,
    KernelRuntimeDescriptor? descriptor,
  }) {
    final resolved =
        descriptor ?? kernel?.descriptor ?? kDefaultAgentKernel.descriptor;
    return _safeInvokeMap(
      'mac.installCliCore',
      null,
      resolved.formatMacCliInstallUnsupportedMessage(),
    );
  }

  // ---------------------------------------------------------------------------
  // Phase 3-A / 4-A: Scripting System Channels
  // (LocalAuth, Calendar, Reminder, Contacts, Vision OCR, Device Status/Brightness)
  // ---------------------------------------------------------------------------

  static Object? _normalizeChannelValue(Object? value) {
    if (value is Map) {
      return <String, dynamic>{
        for (final entry in value.entries)
          entry.key.toString(): _normalizeChannelValue(entry.value),
      };
    }
    if (value is List) {
      return <dynamic>[for (final item in value) _normalizeChannelValue(item)];
    }
    return value;
  }

  static Map<String, dynamic>? _normalizeChannelMap(Map<Object?, Object?>? raw) {
    if (raw == null) return null;
    return <String, dynamic>{
      for (final entry in raw.entries)
        entry.key.toString(): _normalizeChannelValue(entry.value),
    };
  }

  static Object? _serializeBridgeDate(Object? value) {
    if (value == null) return null;
    if (value is DateTime) return value.toUtc().toIso8601String();
    if (value is num) return value;
    final text = value.toString().trim();
    return text.isEmpty ? null : text;
  }

  Future<Map<String, dynamic>> localAuthCanEvaluate({
    bool allowDeviceCredential = true,
  }) async {
    if (!hasNativeChannel) {
      return const <String, dynamic>{
        'ok': false,
        'canEvaluate': false,
        'biometryType': 'none',
        'unsupported': true,
        'error': '当前运行环境不支持本地生物识别通道',
      };
    }
    final res = _normalizeChannelMap(
      await _safeInvoke<Map<Object?, Object?>>('localAuth.canEvaluate', {
        'allowDeviceCredential': allowDeviceCredential,
      }),
    );
    if (res == null) {
      return const <String, dynamic>{
        'ok': false,
        'canEvaluate': false,
        'biometryType': 'none',
        'bridgeUnavailable': true,
        'error': '原生生物识别通道暂不可用',
      };
    }
    return res;
  }

  Future<Map<String, dynamic>> localAuthAuthenticate({
    String reason = '验证身份以继续',
    bool allowDeviceCredential = true,
    String? cancelTitle,
    String? fallbackTitle,
  }) async {
    if (!hasNativeChannel) {
      return const <String, dynamic>{
        'ok': false,
        'biometryType': 'none',
        'unsupported': true,
        'error': '当前运行环境不支持本地生物识别通道',
      };
    }
    final res = _normalizeChannelMap(
      await _safeInvoke<Map<Object?, Object?>>('localAuth.authenticate', {
        'reason': reason.trim().isEmpty ? '验证身份以继续' : reason.trim(),
        'allowDeviceCredential': allowDeviceCredential,
        if (cancelTitle != null && cancelTitle.trim().isNotEmpty)
          'cancelTitle': cancelTitle.trim(),
        if (fallbackTitle != null) 'fallbackTitle': fallbackTitle,
      }),
    );
    if (res == null) {
      return const <String, dynamic>{
        'ok': false,
        'biometryType': 'none',
        'bridgeUnavailable': true,
        'error': '原生生物识别通道暂不可用',
      };
    }
    return res;
  }

  Future<Map<String, dynamic>> calendarListCalendars({
    String entityType = 'event',
  }) async {
    if (!hasNativeChannel) {
      return const <String, dynamic>{
        'ok': false,
        'calendars': <Map<String, dynamic>>[],
        'unsupported': true,
        'error': '当前运行环境不支持原生系统日历通道',
      };
    }
    final res = _normalizeChannelMap(
      await _safeInvoke<Map<Object?, Object?>>('calendar.listCalendars', {
        'entityType': entityType,
      }),
    );
    if (res == null) {
      return const <String, dynamic>{
        'ok': false,
        'calendars': <Map<String, dynamic>>[],
        'bridgeUnavailable': true,
        'error': '原生系统日历通道暂不可用',
      };
    }
    return res;
  }

  Future<Map<String, dynamic>> calendarListEvents({
    Object? startDate,
    Object? endDate,
    List<String>? calendarIds,
    int limit = 200,
  }) async {
    if (!hasNativeChannel) {
      return const <String, dynamic>{
        'ok': false,
        'events': <Map<String, dynamic>>[],
        'unsupported': true,
        'error': '当前运行环境不支持原生系统日历通道',
      };
    }
    final start = _serializeBridgeDate(startDate);
    final end = _serializeBridgeDate(endDate);
    final res = _normalizeChannelMap(
      await _safeInvoke<Map<Object?, Object?>>('calendar.listEvents', {
        if (start != null) 'startDate': start,
        if (end != null) 'endDate': end,
        if (calendarIds != null && calendarIds.isNotEmpty) 'calendarIds': calendarIds,
        'limit': limit.clamp(1, 1000),
      }),
    );
    if (res == null) {
      return const <String, dynamic>{
        'ok': false,
        'events': <Map<String, dynamic>>[],
        'bridgeUnavailable': true,
        'error': '原生系统日历通道暂不可用',
      };
    }
    return res;
  }

  Future<Map<String, dynamic>> calendarCreateEvent({
    required String title,
    Object? startDate,
    Object? endDate,
    String? notes,
    String? location,
    String? url,
    bool isAllDay = false,
    String? calendarId,
  }) async {
    final cleanTitle = title.trim();
    if (cleanTitle.isEmpty) {
      return const <String, dynamic>{'ok': false, 'error': '日程标题不能为空'};
    }
    if (!hasNativeChannel) {
      return const <String, dynamic>{
        'ok': false,
        'unsupported': true,
        'error': '当前运行环境不支持原生系统日历通道',
      };
    }
    final start = _serializeBridgeDate(startDate);
    final end = _serializeBridgeDate(endDate);
    final res = _normalizeChannelMap(
      await _safeInvoke<Map<Object?, Object?>>('calendar.createEvent', {
        'title': cleanTitle,
        if (start != null) 'startDate': start,
        if (end != null) 'endDate': end,
        if (notes != null) 'notes': notes,
        if (location != null) 'location': location,
        if (url != null && url.trim().isNotEmpty) 'url': url.trim(),
        'isAllDay': isAllDay,
        if (calendarId != null && calendarId.trim().isNotEmpty)
          'calendarId': calendarId.trim(),
      }),
    );
    if (res == null) {
      return const <String, dynamic>{
        'ok': false,
        'bridgeUnavailable': true,
        'error': '原生系统日历通道暂不可用',
      };
    }
    return res;
  }

  Future<Map<String, dynamic>> calendarDeleteEvent(String id) async {
    final cleanId = id.trim();
    if (cleanId.isEmpty) {
      return const <String, dynamic>{'ok': false, 'deleted': false, 'error': '缺少日程 id'};
    }
    if (!hasNativeChannel) {
      return const <String, dynamic>{
        'ok': false,
        'deleted': false,
        'unsupported': true,
        'error': '当前运行环境不支持原生系统日历通道',
      };
    }
    final res = _normalizeChannelMap(
      await _safeInvoke<Map<Object?, Object?>>('calendar.deleteEvent', {
        'id': cleanId,
      }),
    );
    if (res == null) {
      return const <String, dynamic>{
        'ok': false,
        'deleted': false,
        'bridgeUnavailable': true,
        'error': '原生系统日历通道暂不可用',
      };
    }
    return res;
  }

  Future<Map<String, dynamic>> reminderList({
    bool? completed,
    List<String>? calendarIds,
    int limit = 200,
  }) async {
    if (!hasNativeChannel) {
      return const <String, dynamic>{
        'ok': false,
        'reminders': <Map<String, dynamic>>[],
        'unsupported': true,
        'error': '当前运行环境不支持原生系统提醒事项通道',
      };
    }
    final res = _normalizeChannelMap(
      await _safeInvoke<Map<Object?, Object?>>('reminder.list', {
        if (completed != null) 'completed': completed,
        if (calendarIds != null && calendarIds.isNotEmpty) 'calendarIds': calendarIds,
        'limit': limit.clamp(1, 1000),
      }),
    );
    if (res == null) {
      return const <String, dynamic>{
        'ok': false,
        'reminders': <Map<String, dynamic>>[],
        'bridgeUnavailable': true,
        'error': '原生系统提醒事项通道暂不可用',
      };
    }
    return res;
  }

  Future<Map<String, dynamic>> reminderCreate({
    required String title,
    String? notes,
    Object? dueDate,
    int priority = 0,
    String? calendarId,
  }) async {
    final cleanTitle = title.trim();
    if (cleanTitle.isEmpty) {
      return const <String, dynamic>{'ok': false, 'error': '提醒标题不能为空'};
    }
    if (!hasNativeChannel) {
      return const <String, dynamic>{
        'ok': false,
        'unsupported': true,
        'error': '当前运行环境不支持原生系统提醒事项通道',
      };
    }
    final due = _serializeBridgeDate(dueDate);
    final res = _normalizeChannelMap(
      await _safeInvoke<Map<Object?, Object?>>('reminder.create', {
        'title': cleanTitle,
        if (notes != null) 'notes': notes,
        if (due != null) 'dueDate': due,
        'priority': priority.clamp(0, 9),
        if (calendarId != null && calendarId.trim().isNotEmpty)
          'calendarId': calendarId.trim(),
      }),
    );
    if (res == null) {
      return const <String, dynamic>{
        'ok': false,
        'bridgeUnavailable': true,
        'error': '原生系统提醒事项通道暂不可用',
      };
    }
    return res;
  }

  Future<Map<String, dynamic>> reminderComplete(
    String id, {
    bool completed = true,
  }) async {
    final cleanId = id.trim();
    if (cleanId.isEmpty) {
      return const <String, dynamic>{'ok': false, 'error': '缺少提醒 id'};
    }
    if (!hasNativeChannel) {
      return const <String, dynamic>{
        'ok': false,
        'unsupported': true,
        'error': '当前运行环境不支持原生系统提醒事项通道',
      };
    }
    final res = _normalizeChannelMap(
      await _safeInvoke<Map<Object?, Object?>>('reminder.complete', {
        'id': cleanId,
        'completed': completed,
      }),
    );
    if (res == null) {
      return const <String, dynamic>{
        'ok': false,
        'bridgeUnavailable': true,
        'error': '原生系统提醒事项通道暂不可用',
      };
    }
    return res;
  }

  Future<Map<String, dynamic>> contactsSearch({
    String query = '',
    int limit = 50,
  }) async {
    if (!hasNativeChannel) {
      return const <String, dynamic>{
        'ok': false,
        'contacts': <Map<String, dynamic>>[],
        'total': 0,
        'unsupported': true,
        'error': '当前运行环境不支持原生系统通讯录通道',
      };
    }
    final res = _normalizeChannelMap(
      await _safeInvoke<Map<Object?, Object?>>('contacts.search', {
        'query': query.trim(),
        'limit': limit.clamp(1, 500),
      }),
    );
    if (res == null) {
      return const <String, dynamic>{
        'ok': false,
        'contacts': <Map<String, dynamic>>[],
        'total': 0,
        'bridgeUnavailable': true,
        'error': '原生系统通讯录通道暂不可用',
      };
    }
    return res;
  }

  Future<Map<String, dynamic>> contactsGetAll({
    int limit = 200,
    int offset = 0,
  }) async {
    if (!hasNativeChannel) {
      return const <String, dynamic>{
        'ok': false,
        'contacts': <Map<String, dynamic>>[],
        'total': 0,
        'unsupported': true,
        'error': '当前运行环境不支持原生系统通讯录通道',
      };
    }
    final res = _normalizeChannelMap(
      await _safeInvoke<Map<Object?, Object?>>('contacts.getAll', {
        'limit': limit.clamp(1, 1000),
        'offset': offset < 0 ? 0 : offset,
      }),
    );
    if (res == null) {
      return const <String, dynamic>{
        'ok': false,
        'contacts': <Map<String, dynamic>>[],
        'total': 0,
        'bridgeUnavailable': true,
        'error': '原生系统通讯录通道暂不可用',
      };
    }
    return res;
  }

  Future<Map<String, dynamic>> visionRecognizeText({
    Uint8List? bytes,
    String? base64,
    String? path,
    bool accurate = true,
    bool usesLanguageCorrection = true,
    List<String>? languages,
  }) async {
    if (!hasNativeChannel) {
      return const <String, dynamic>{
        'ok': false,
        'supported': false,
        'unsupported': true,
        'text': '',
        'blocks': <Map<String, dynamic>>[],
        'error': '当前运行环境不支持原生 Vision OCR 通道',
      };
    }
    final payload = <String, Object?>{
      if (bytes != null && bytes.isNotEmpty) 'bytes': bytes,
      if (base64 != null && base64.trim().isNotEmpty) 'base64': base64.trim(),
      if (path != null && path.trim().isNotEmpty) 'path': path.trim(),
      'accurate': accurate,
      'usesLanguageCorrection': usesLanguageCorrection,
      if (languages != null && languages.isNotEmpty) 'languages': languages,
    };
    final res = _normalizeChannelMap(
      await _safeInvoke<Map<Object?, Object?>>('vision.recognizeText', payload),
    );
    if (res == null) {
      return const <String, dynamic>{
        'ok': false,
        'supported': false,
        'bridgeUnavailable': true,
        'text': '',
        'blocks': <Map<String, dynamic>>[],
        'error': '原生 Vision OCR 通道暂不可用',
      };
    }
    return res;
  }

  Future<Map<String, dynamic>> deviceGetStatus() async {
    if (!hasNativeChannel) {
      return const <String, dynamic>{
        'ok': false,
        'unsupported': true,
        'batteryLevel': -1.0,
        'batteryState': 'unknown',
        'isLowPowerMode': false,
        'brightness': -1.0,
        'orientation': 'unknown',
        'error': '当前运行环境不支持原生设备状态通道',
      };
    }
    final res = _normalizeChannelMap(
      await _safeInvoke<Map<Object?, Object?>>('device.getStatus'),
    );
    if (res == null) {
      return const <String, dynamic>{
        'ok': false,
        'bridgeUnavailable': true,
        'batteryLevel': -1.0,
        'batteryState': 'unknown',
        'isLowPowerMode': false,
        'brightness': -1.0,
        'orientation': 'unknown',
        'error': '原生设备状态通道暂不可用',
      };
    }
    return res;
  }

  Future<Map<String, dynamic>> deviceSetBrightness(double brightness) async {
    final clamped = brightness.isFinite ? brightness.clamp(0.0, 1.0) : 0.5;
    if (!hasNativeChannel) {
      return <String, dynamic>{
        'ok': false,
        'unsupported': true,
        'brightness': clamped,
        'error': '当前运行环境不支持原生屏幕亮度调节',
      };
    }
    final res = _normalizeChannelMap(
      await _safeInvoke<Map<Object?, Object?>>('device.setBrightness', {
        'brightness': clamped,
      }),
    );
    if (res == null) {
      return <String, dynamic>{
        'ok': false,
        'bridgeUnavailable': true,
        'brightness': clamped,
        'error': '原生屏幕亮度调节通道暂不可用',
      };
    }
    return res;
  }
}

class IncomingSharedPayload {
  const IncomingSharedPayload({
    required this.kind,
    required this.text,
    required this.files,
  });

  final String kind; // share | process_text
  final String text;
  final List<PickedAttachment> files;
}

class AppPackageVersion {
  const AppPackageVersion({
    required this.versionName,
    required this.buildNumber,
    required this.packageName,
  });

  final String versionName;
  final int buildNumber;
  final String packageName;
}
