import 'package:flutter/foundation.dart';
import 'package:gbridge_client/gbridge_client.dart';

import '../state/app_state.dart';
import 'native_bridge.dart';

/// Pure-Dart, deterministic redaction and troubleshooting report generator
/// ("Preflight Doctor & Diagnostics Bundle") for GrassBag.
///
/// Guarantees:
/// - Never emits raw Bearer tokens, auth/API keys, URL secret query parameters,
///   kernel session/auth cookies (delegated to [KernelAuthPolicy]),
///   or user credentials embedded in URLs.
/// - Zero-trace guard for temporary/ephemeral chats: never reads chat message
///   bodies, temporary workspace paths, or ephemeral session IDs from state, and
///   actively scrubs any `ephem-*` / `grassbag-ephemeral` traces from logs/errors.
/// - Safe for all targets (Android, iOS, macOS, Web, Desktop) with zero `dart:io`
///   dependency.
class DiagnosticsReportBuilder {
  DiagnosticsReportBuilder._();

  static const int defaultMaxLogLines = 60;
  static const int defaultMaxLogChars = 8000;
  static const int defaultMaxErrors = 15;
  static const int defaultMaxErrorDetailChars = 320;
  static const int defaultMaxTotalChars = 16000;

  /// Generates a GitHub-Issue-ready Markdown diagnostics report from [state].
  ///
  /// Optional [platformLabel], [osVersion], [buildMode], and [generatedAt]
  /// allow callers and tests to supply runtime metadata deterministically.
  static String generate(
    GrassBagAppState state, {
    String? platformLabel,
    String? osVersion,
    String? buildMode,
    DateTime? generatedAt,
    int maxLogLines = defaultMaxLogLines,
    int maxLogChars = defaultMaxLogChars,
    int maxErrors = defaultMaxErrors,
    int maxTotalChars = defaultMaxTotalChars,
    Iterable<String> extraEphemeralPaths = const [],
    Iterable<String> extraEphemeralIds = const [],
  }) {
    final now = (generatedAt ?? DateTime.now()).toUtc();
    final resolvedPlatform = (platformLabel?.trim().isNotEmpty == true)
        ? platformLabel!.trim()
        : _detectPlatformLabel();
    final resolvedBuildMode = (buildMode?.trim().isNotEmpty == true)
        ? buildMode!.trim()
        : _detectBuildMode();

    // Collect dynamic zero-trace scrub targets from live state without ever
    // rendering them into the report.
    final scrubPaths = <String>{
      for (final p in extraEphemeralPaths)
        if (p.trim().isNotEmpty) p.trim(),
      if (state.temporaryChatCwd != null &&
          state.temporaryChatCwd!.trim().isNotEmpty)
        state.temporaryChatCwd!.trim(),
    };
    final scrubIds = <String>{
      for (final id in extraEphemeralIds)
        if (id.trim().isNotEmpty) id.trim(),
      if (state.isTemporaryChat &&
          state.activeSessionId != null &&
          state.activeSessionId!.trim().isNotEmpty)
        state.activeSessionId!.trim(),
    };

    String scrub(String raw) => DiagnosticsRedactor.redactText(
          raw,
          ephemeralPaths: scrubPaths,
          ephemeralSessionIds: scrubIds,
          authPolicy: state.kernel.authPolicy,
        );

    final buf = StringBuffer();
    buf.writeln('# GrassBag 脱敏诊断报告');
    buf.writeln();
    buf.writeln('> 已自动执行确定性脱敏：擦除 Token、Cookie、API Key、敏感主机信息及临时聊天痕迹。');
    buf.writeln();

    // 1. App & Runtime Environment
    buf.writeln('## 1. 应用与运行环境');
    buf.writeln('- 应用版本: v${state.appVersionLabel}');
    buf.writeln('- 构建模式: $resolvedBuildMode');
    buf.writeln('- 运行平台: $resolvedPlatform');
    final runtimeOs = _buildOsSummary(state, resolvedPlatform, osVersion);
    if (runtimeOs != null) {
      buf.writeln('- 系统与架构: ${scrub(runtimeOs)}');
    }
    buf.writeln(
      '- 界面与性能: 材质=${state.glassTier.name}, 温控降档=${state.effectiveThermalReliefLevel}, 系统代理=${_boolLabel(state.useSystemProxy)}',
    );
    if (resolvedPlatform == 'iOS' || resolvedPlatform == 'macOS') {
      buf.writeln('- Apple 原生界面: ${_boolLabel(state.useAppleNativeUi)}');
    }
    buf.writeln('- 报告时间 (UTC): ${now.toIso8601String()}');
    buf.writeln();

    // 2. Connection & Host Summary
    buf.writeln('## 2. 连接与主机摘要');
    final activeHost = _resolveActiveHost(state);
    final caps = state.isDshConnected ? state.liveCapabilities : null;
    final remoteHostsCount = state.hosts.where((h) => !h.isLocal).length;
    final rawKernelName = state.kernel.descriptor.effectiveShortName.trim();
    final kernelLabel = rawKernelName.isNotEmpty ? rawKernelName : '运行时核心';
    buf.writeln(
      '- 连接阶段: ${_connectionPhaseLabel(state.connectionPhase)} (${state.connectionPhase.name}) · $kernelLabel 可用=${_boolLabel(state.isDshConnected)}',
    );
    buf.writeln(
      '- 传输模式: ${_describeTransportMode(activeHost, state.nativeRuntimeStatus, caps)}',
    );
    buf.writeln(
      '- 主机清单: 共 ${state.hosts.length} 台（远程 $remoteHostsCount 台）',
    );
    if (activeHost != null) {
      buf.writeln(
        '- 当前主机: ${activeHost.isLocal ? '本机' : DiagnosticsRedactor.sanitizeHostLabel(activeHost.name)} (${activeHost.isLocal ? 'local' : 'remote'})',
      );
      buf.writeln(
        '- 地址摘要: ${DiagnosticsRedactor.sanitizeHostAddress(activeHost.address)}',
      );
      buf.writeln(
        '- 连接标志: online=${activeHost.online}, bridged=${activeHost.bridged}, directMode=${activeHost.directMode}, allowBadCert=${activeHost.allowBadCertificates}, insecurePublicHttp=${activeHost.isInsecurePublicHttp}',
      );
      buf.writeln(
        '- 凭据状态: Token ${activeHost.token?.trim().isNotEmpty == true ? '已配置' : '未配置'} · Cookie ${activeHost.hasSavedCookie ? '已保存' : '未保存'}',
      );
      if (activeHost.latency.trim().isNotEmpty) {
        buf.writeln('- 延迟: ${scrub(activeHost.latency.trim())}');
      }
      final bridgeMode =
          caps?.bridgeMode?.trim().isNotEmpty == true
              ? caps!.bridgeMode!.trim()
              : (activeHost.bridgeMode?.trim() ?? '');
      if (bridgeMode.isNotEmpty) {
        buf.writeln('- 桥接模式: ${scrub(bridgeMode)}');
      }
      final kernelVer = caps?.dshVersion.trim().isNotEmpty == true &&
              caps!.dshVersion != 'unknown'
          ? caps.dshVersion.trim()
          : activeHost.dshVersion.trim();
      if (kernelVer.isNotEmpty && kernelVer != 'unknown') {
        buf.writeln('- $kernelLabel 版本: ${scrub(kernelVer)}');
      }
      if (activeHost.helperVersion?.trim().isNotEmpty == true) {
        buf.writeln('- Bridge 版本: ${scrub(activeHost.helperVersion!.trim())}');
      }
      final errCode = activeHost.displayErrorCode ?? activeHost.lastErrorCode;
      if (errCode != null && errCode.trim().isNotEmpty) {
        buf.writeln('- 最近连接错误码: ${scrub(errCode.trim())}');
      }
      if (activeHost.lastError != null &&
          activeHost.lastError!.trim().isNotEmpty) {
        buf.writeln(
          '- 最近连接错误: ${_truncateSingleLine(scrub(activeHost.lastError!.trim()), defaultMaxErrorDetailChars)}',
        );
      }
    } else {
      buf.writeln('- 当前主机: 无可用主机配置');
    }
    buf.writeln();

    // 3. Capabilities & Permissions
    buf.writeln('## 3. 能力与权限状态');
    _writeHostCapabilitiesSection(buf, state, caps, scrub);
    _writeLocalRuntimeSection(buf, state, activeHost, scrub);
    _writePermissionsSection(buf, state, resolvedPlatform, scrub);
    buf.writeln();

    // 4. Recent Errors
    buf.writeln('## 4. 最近错误告警');
    _writeRecentErrorsSection(buf, state.recentErrors, maxErrors, scrub);
    buf.writeln();

    // 5. Recent Engine / Diagnostics Logs
    buf.writeln('## 5. 最近引擎/诊断日志');
    _writeEngineLogsSection(
      buf,
      state.engineLogs,
      maxLogLines: maxLogLines,
      maxLogChars: maxLogChars,
      scrub: scrub,
    );

    // Final safety pass over the entire rendered document guarantees
    // zero credential / ephemeral leakage even across formatted boundaries.
    var output = scrub(buf.toString()).trimRight();
    if (maxTotalChars > 0 && output.length > maxTotalChars) {
      const marker = '\n\n...[报告超出长度上限，已截断]';
      final keep = (maxTotalChars - marker.length).clamp(0, output.length);
      output = '${output.substring(0, keep)}$marker';
    }
    return '$output\n';
  }

  static ManagedHost? _resolveActiveHost(GrassBagAppState state) {
    if (state.hosts.isEmpty) return null;
    for (final h in state.hosts) {
      if (h.id == state.activeHostId) return h;
    }
    return state.hosts.first;
  }

  static String _detectPlatformLabel() {
    if (kIsWeb) return 'Web';
    return switch (defaultTargetPlatform) {
      TargetPlatform.android => 'Android',
      TargetPlatform.iOS => 'iOS',
      TargetPlatform.macOS => 'macOS',
      TargetPlatform.linux => 'Linux',
      TargetPlatform.windows => 'Windows',
      TargetPlatform.fuchsia => 'Fuchsia',
    };
  }

  static String _detectBuildMode() {
    if (kReleaseMode) return 'release';
    if (kProfileMode) return 'profile';
    return 'debug';
  }

  static String? _buildOsSummary(
    GrassBagAppState state,
    String platformLabel,
    String? osVersion,
  ) {
    final parts = <String>[];
    if (osVersion != null && osVersion.trim().isNotEmpty) {
      parts.add(osVersion.trim());
    }
    if (platformLabel == 'Android') {
      final rt = state.nativeRuntimeStatus;
      final sdk = rt.sdkInt > 0 ? rt.sdkInt : state.nativePermissions.sdkInt;
      if (sdk > 0) parts.add('Android SDK $sdk');
      if (rt.deviceAbi.trim().isNotEmpty) {
        parts.add('ABI ${rt.deviceAbi.trim()}');
      }
    }
    return parts.isEmpty ? null : parts.join(' · ');
  }

  static String _connectionPhaseLabel(ConnectionPhase phase) => switch (phase) {
        ConnectionPhase.connected => '已连接',
        ConnectionPhase.disconnected => '未连接',
        ConnectionPhase.connecting => '连接中',
        ConnectionPhase.reconnecting => '重连中',
        ConnectionPhase.bootstrapping => '准备中',
        ConnectionPhase.needsAuth => '待授权',
        ConnectionPhase.error => '连接失败',
      };

  static String _describeTransportMode(
    ManagedHost? host,
    NativeRuntimeStatus rt,
    Capabilities? caps,
  ) {
    if (host == null) return '未选择主机';
    if (host.isLocal) {
      if (rt.udsReady) return '本机容器 UDS (local-uds)';
      final bm = caps?.bridgeMode?.trim().isNotEmpty == true
          ? caps!.bridgeMode!.trim()
          : (host.bridgeMode?.trim() ?? '');
      if (bm.isNotEmpty) return '本机托管 ($bm)';
      return '本机托管 (local)';
    }
    if (host.directMode) return '远程直连 / Vanilla Mux (direct)';
    final bm = (caps?.bridgeMode ?? host.bridgeMode ?? '').trim().toLowerCase();
    if (bm == 'lan' || host.isDesktopLanBridge) {
      return '远程局域网桥接 (remote-lan)';
    }
    if (host.bridged) {
      return bm.isNotEmpty ? '远程增强桥接 ($bm)' : '远程增强桥接 (bridged)';
    }
    return '远程主机 (remote)';
  }

  static void _writeHostCapabilitiesSection(
    StringBuffer buf,
    GrassBagAppState state,
    Capabilities? caps,
    String Function(String) scrub,
  ) {
    if (caps == null) {
      buf.writeln('- 主机能力清单: 未加载（当前未连接或尚未同步）');
      return;
    }
    final okDomains = <String>[];
    final disabledDomains = <String>[];
    final sortedKeys = caps.domains.keys.toList()..sort();
    for (final key in sortedKeys) {
      final dom = caps.domains[key]!;
      if (dom.ok) {
        okDomains.add(key);
      } else {
        final reason = dom.reason?.trim() ?? '';
        disabledDomains.add(
          reason.isEmpty ? key : '$key(${scrub(reason)})',
        );
      }
    }
    buf.writeln(
      '- 主机能力清单: ${okDomains.length}/${sortedKeys.length} 组可用 · RPC 接口 ${caps.endpointsCount} · 配置模块 ${state.effectiveDshNamespaces.length}',
    );
    if (okDomains.isNotEmpty) {
      buf.writeln('- 可用域: ${okDomains.join(', ')}');
    }
    if (disabledDomains.isNotEmpty) {
      buf.writeln('- 不可用域: ${disabledDomains.join(', ')}');
    }
  }

  static void _writeLocalRuntimeSection(
    StringBuffer buf,
    GrassBagAppState state,
    ManagedHost? activeHost,
    String Function(String) scrub,
  ) {
    final rt = state.nativeRuntimeStatus;
    final relevant = activeHost?.isLocal == true ||
        state.nativeStatusHydrated ||
        rt.initialized ||
        rt.containerExtracted ||
        rt.engineRunning ||
        rt.udsReady ||
        rt.bridgeReady ||
        (rt.engineError != null && rt.engineError!.trim().isNotEmpty);
    if (!relevant) {
      buf.writeln('- 本机容器引擎: 未激活 / 不适用');
      return;
    }
    buf.writeln(
      '- 本机容器引擎: state=${scrub(rt.engineState)}, running=${rt.engineRunning}, initialized=${rt.initialized}, containerExtracted=${rt.containerExtracted}, executor=${scrub(rt.executorMode)}',
    );
    buf.writeln(
      '- 容器传输与槽位: udsReady=${rt.udsReady}, bridgeReady=${rt.bridgeReady}, activeSlot=${scrub(rt.activeSlot)}, canRollback=${rt.canRollback}, sdcardMounted=${rt.sdcardMounted}, toolkits=${rt.installedToolkits.length}',
    );
    if (rt.containerVersion.trim().isNotEmpty) {
      buf.writeln('- 容器镜像: ${scrub(rt.containerVersion.trim())}');
    }
    if (rt.engineError != null && rt.engineError!.trim().isNotEmpty) {
      buf.writeln(
        '- 引擎异常: ${_truncateSingleLine(scrub(rt.engineError!.trim()), defaultMaxErrorDetailChars)}',
      );
    }
  }

  static void _writePermissionsSection(
    StringBuffer buf,
    GrassBagAppState state,
    String platformLabel,
    String Function(String) scrub,
  ) {
    final perm = state.nativePermissions;
    final adb = state.adbPrivilege;
    final hasAnyPermissionSignal = platformLabel == 'Android' ||
        state.nativeStatusHydrated ||
        state.phoneAccessibility ||
        state.phoneOverlay ||
        state.phoneShizuku ||
        state.phoneVirtualDisplayEnabled ||
        state.virtualDisplayActive ||
        perm.accessibilityEnabled ||
        perm.overlayGranted ||
        perm.shizukuInstalled ||
        adb.privilegeReady ||
        adb.shizukuInstalled;

    if (!hasAnyPermissionSignal) {
      buf.writeln('- 设备权限与控制: 当前平台无移动权限项');
      return;
    }

    final a11yEnabled = state.phoneAccessibility || perm.accessibilityEnabled;
    final overlayEnabled = state.phoneOverlay || perm.overlayGranted;
    final shizukuInstalled =
        perm.shizukuInstalled || adb.shizukuInstalled || state.phoneShizuku;
    final shizukuRunning =
        perm.shizukuRunning || adb.shizukuRunning || state.phoneShizuku;
    final shizukuAuthorized =
        perm.shizukuAuthorized || adb.shizukuAuthorized || state.phoneShizuku;
    final shizukuHealthy = perm.shizukuHealthy || adb.shizukuHealthy;
    final privChannel = adb.activeChannel != 'none'
        ? adb.activeChannel
        : perm.activePrivilegeChannel;
    final privReady = adb.privilegeReady || perm.adbPrivilegeReady;

    buf.writeln(
      '- 核心权限: 无障碍=${_boolLabel(a11yEnabled)}${perm.accessibilityNeedsRetoggle ? '(需重新开关)' : ''}, 悬浮窗=${_boolLabel(overlayEnabled)}, 存储=${_boolLabel(perm.allFilesGranted)}, 忽略电池优化=${_boolLabel(perm.batteryOptIgnored)}, 后台受限=${_boolLabel(perm.backgroundRestricted)}, 通知=${_boolLabel(perm.notificationsGranted)}',
    );
    buf.writeln(
      '- Shizuku / ADB 提权: 通道=${scrub(privChannel)}, 就绪=${_boolLabel(privReady)}, Shizuku(安装=$shizukuInstalled/运行=$shizukuRunning/授权=$shizukuAuthorized/健康=$shizukuHealthy), 无线ADB=${_boolLabel(adb.adbConnected)}',
    );
    buf.writeln(
      '- 虚拟屏: 开关=${_boolLabel(state.phoneVirtualDisplayEnabled)}, 活跃=${_boolLabel(state.virtualDisplayActive)}',
    );
    if (adb.lastError != null && adb.lastError!.trim().isNotEmpty) {
      buf.writeln(
        '- 提权通道错误: ${_truncateSingleLine(scrub(adb.lastError!.trim()), defaultMaxErrorDetailChars)}',
      );
    }
  }

  static void _writeRecentErrorsSection(
    StringBuffer buf,
    List<AppErrorRecord> errors,
    int maxErrors,
    String Function(String) scrub,
  ) {
    if (errors.isEmpty || maxErrors <= 0) {
      buf.writeln('- 无最近错误告警');
      return;
    }
    final slice = errors.length > maxErrors
        ? errors.sublist(errors.length - maxErrors)
        : errors;
    if (errors.length > slice.length) {
      buf.writeln(
        '- 共 ${errors.length} 条，显示最近 ${slice.length} 条（已省略更早 ${errors.length - slice.length} 条）',
      );
    }
    for (final err in slice) {
      final ts = err.timestamp.toUtc().toIso8601String();
      final summary = _truncateSingleLine(scrub(err.summary.trim()), 160);
      final detail = _truncateSingleLine(
        scrub(err.detail.trim()),
        defaultMaxErrorDetailChars,
      );
      if (detail.isEmpty || detail == summary) {
        buf.writeln('- [$ts] $summary');
      } else {
        buf.writeln('- [$ts] $summary | $detail');
      }
    }
  }

  static void _writeEngineLogsSection(
    StringBuffer buf,
    List<String> logs, {
    required int maxLogLines,
    required int maxLogChars,
    required String Function(String) scrub,
  }) {
    if (logs.isEmpty || maxLogLines <= 0) {
      buf.writeln('（暂无引擎/诊断日志）');
      return;
    }
    final droppedLines = logs.length > maxLogLines ? logs.length - maxLogLines : 0;
    final tail = droppedLines > 0 ? logs.sublist(droppedLines) : logs;
    final redactedLines = <String>[
      for (final line in tail) scrub(line),
    ];

    var joined = redactedLines.join('\n');
    var charTruncated = false;
    if (maxLogChars > 0 && joined.length > maxLogChars) {
      // Preserve the most recent tail characters when exceeding the budget.
      joined = joined.substring(joined.length - maxLogChars);
      final firstNewline = joined.indexOf('\n');
      if (firstNewline > 0 && firstNewline < 160) {
        joined = joined.substring(firstNewline + 1);
      }
      charTruncated = true;
    }

    if (droppedLines > 0 || charTruncated) {
      final notes = <String>[
        if (droppedLines > 0) '显示最近 ${tail.length}/${logs.length} 行，省略更早 $droppedLines 行',
        if (charTruncated) '已按最大 $maxLogChars 字符截断保留尾部日志',
      ];
      buf.writeln('> ${notes.join('；')}');
    }
    buf.writeln('```text');
    buf.writeln(joined);
    buf.writeln('```');
  }

  static String _truncateSingleLine(String text, int maxChars) {
    final normalized = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (normalized.length <= maxChars) return normalized;
    return '${normalized.substring(0, maxChars)}…';
  }

  static String _boolLabel(bool value) => value ? '是' : '否';
}

/// Deterministic credential, PII, and temporary-chat redaction pipeline.
class DiagnosticsRedactor {
  DiagnosticsRedactor._();

  static final RegExp _pemPrivateKeyRe = RegExp(
    r'-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----',
    multiLine: true,
  );

  // Ephemeral chat paths (POSIX and Windows) containing `grassbag-ephemeral`.
  static final RegExp _ephemeralPosixPathRe = RegExp(
    r'''(?:file://)?(?:/[^\s"'`<>|;,)]*\.?grassbag-ephemeral[^\s"'`<>|;,)]*|\.?grassbag-ephemeral/[^\s"'`<>|;,)]*)''',
    caseSensitive: false,
  );
  static final RegExp _ephemeralWindowsPathRe = RegExp(
    r'''[A-Za-z]:\\[^\s"'`<>|;,)]*\.?grassbag-ephemeral[^\s"'`<>|;,)]*''',
    caseSensitive: false,
  );

  // Ephemeral session/turn/terminal/client IDs (e.g. `ephem-abc123`, `session-ephem-1`).
  static final RegExp _ephemeralIdRe = RegExp(
    r'(?<![A-Za-z0-9_])(?:session-|term-|turn-|client-|ws-)?ephem-[A-Za-z0-9._-]+',
    caseSensitive: false,
  );

  // Ephemeral lease field in JSON or key=value form.
  static final RegExp _ephemeralLeaseRe = RegExp(
    r'''(["']?ephemeral_?lease["']?\s*[:=]\s*["']?)([^"'\s&,;}\]]+)''',
    caseSensitive: false,
  );

  // Authorization header (HTTP header or JSON key-value).
  static final RegExp _authHeaderRe = RegExp(
    r'''(["']?Authorization["']?\s*:\s*["']?)(Bearer|Basic|Token|Digest)\s+([^\s"'`,;}\]]+)''',
    caseSensitive: false,
  );

  // Standalone `Bearer <token>` anywhere in text.
  static final RegExp _bearerTokenRe = RegExp(
    r'\b(Bearer)\s+([A-Za-z0-9._~+/=-]{6,})',
    caseSensitive: false,
  );

  // Custom token HTTP headers (including CSRF/XSRF headers).
  static final RegExp _customAuthHeaderRe = RegExp(
    r'''(["']?X-(?:Auth-Token|Api-Key|Bridge-Token|Dsh-Token|Pairing-Token|Session-Token|Csrf-Token|Xsrf-Token)["']?\s*:\s*["']?)([^\s"'`,;}\]]+)''',
    caseSensitive: false,
  );

  // Generic HTTP Cookie / Set-Cookie header scrubbers (default-deny for cookie
  // values except RFC 6265 attributes and harmless UI preference keys).
  static final RegExp _quotedCookieHeaderRe = RegExp(
    r'''(?<![A-Za-z0-9_-])(["'](?:Set-)?Cookie["']\s*:\s*)(?:"([^"\r\n]+)"|'([^'\r\n]+)')''',
    caseSensitive: false,
  );
  static final RegExp _rawCookieHeaderRe = RegExp(
    r'''(?<![A-Za-z0-9_-])((?:Set-)?Cookie\s*:\s*)([^\r\n]+)''',
    caseSensitive: false,
  );
  static final RegExp _cookiePairRe = RegExp(
    r'''([^=;\s"'`<>},]+)=("[^"\r\n]*"|'[^'\r\n]*'|[^;\s"'`<>},]+)''',
  );
  static const Set<String> _safeCookieKeys = {
    'path',
    'domain',
    'expires',
    'max-age',
    'samesite',
    'priority',
    'partitioned',
    'secure',
    'httponly',
    'theme',
    'locale',
    'lang',
  };

  // URL userinfo: `https://user:pass@host`
  static final RegExp _urlUserInfoRe = RegExp(
    r'''(\b(?:https?|wss?)://)([^/\s:@"'`<>]+:[^/\s@"'`<>]+)@''',
    caseSensitive: false,
  );

  // Sensitive URL query parameters (`?token=`, `&token=`, `?p=`, `&p=`, `?key=`, `?secret=`, `?pairing=`, etc.)
  static final RegExp _sensitiveQueryParamRe = RegExp(
    r'''([?&])(token|p|key|api_?key|secret|client[_-]?secret|private[_-]?key|(?:x[_-]?)?csrf[_-]?token|pairing|pair_?code|pass|password|auth|access_?token|refresh_?token|session|session_?id|sid|cookie|ephemeral_?lease|lease)=([^&#\s"'`<>)\]]+)''',
    caseSensitive: false,
  );

  // Common third-party API keys & secrets.
  static final RegExp _skApiKeyRe = RegExp(
    r'(?<![A-Za-z0-9_-])sk-[A-Za-z0-9_-]{10,}(?![A-Za-z0-9_-])',
  );
  static final RegExp _githubTokenRe = RegExp(
    r'(?<![A-Za-z0-9_])(?:(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{12,}|github_pat_[A-Za-z0-9_]{16,})(?![A-Za-z0-9_])',
  );
  static final RegExp _googleApiKeyRe = RegExp(
    r'(?<![A-Za-z0-9_])AIza[0-9A-Za-z_-]{16,}(?![A-Za-z0-9_-])',
  );
  static final RegExp _slackTokenRe = RegExp(
    r'(?<![A-Za-z0-9_])xox[baprs]-[0-9A-Za-z-]{10,}(?![A-Za-z0-9-])',
  );
  static final RegExp _awsAccessKeyRe = RegExp(
    r'(?<![A-Za-z0-9_])AKIA[0-9A-Z]{16}(?![A-Za-z0-9])',
  );
  static final RegExp _jwtRe = RegExp(
    r'(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{8,}(?![A-Za-z0-9_-])',
  );

  // JSON secret fields (`"token": "..."`, `"apiKey": "..."`, `"client_secret": "..."`, `"private_key": "..."`, etc.).
  static final RegExp _jsonSecretFieldRe = RegExp(
    r'("(?:token|access_?token|refresh_?token|api_?key|secret|client[_-]?secret|private[_-]?key|(?:x[_-]?)?csrf[_-]?token|x[_-]?xsrf[_-]?token|password|passwd|session_?cookie|session_?token|bridge_?token|pairing_?code|pair_?code|ephemeral_?session(?:_?id)?)"\s*:\s*")([^"]+)(")',
    caseSensitive: false,
  );

  // High-value named credential pairs in `key: value` or `key=value` format.
  static final RegExp _namedCredentialKvRe = RegExp(
    r'''(?<![A-Za-z0-9_-])(["']?(?:client[_-]?secret|private[_-]?key|(?:x[_-]?)?csrf[_-]?token|x[_-]?xsrf[_-]?token)["']?\s*[:=]\s*["']?)([^\s"'`,;<>}&)\]]+)''',
    caseSensitive: false,
  );

  // Standalone sensitive key=value pairs (`session=...`, `token=...`, etc.) outside URLs/cookies.
  static final RegExp _kvSecretRe = RegExp(
    r'''(?<![A-Za-z0-9_-])(session|session_id|token|access_token|refresh_token|api_key|apikey|secret|client[_-]?secret|private[_-]?key|(?:x[_-]?)?csrf[_-]?token|pairing_code|password|ephemeral_session|ephemeral_session_id)=([^;\s"'`<>},&)\]]+)''',
    caseSensitive: false,
  );

  // Public IPv4 detection (masked to `<first>.*.*.*` while leaving loopback/private LAN intact in logs).
  static final RegExp _ipv4Re = RegExp(
    r'(?<![A-Za-z0-9._-])(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(?![A-Za-z0-9._-])',
  );

  /// Applies the full deterministic redaction pipeline to arbitrary text.
  static String redactText(
    String input, {
    Iterable<String> ephemeralPaths = const [],
    Iterable<String> ephemeralSessionIds = const [],
    bool maskPublicIps = true,
    KernelAuthPolicy? authPolicy,
  }) {
    if (input.isEmpty) return input;
    var out = input;

    // 1. PEM private keys.
    out = out.replaceAll(_pemPrivateKeyRe, '[REDACTED_PRIVATE_KEY]');

    // 2. Dynamic exact ephemeral targets (longest first so nested paths redact cleanly).
    final sortedPaths = ephemeralPaths
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toSet()
        .toList()
      ..sort((a, b) => b.length.compareTo(a.length));
    for (final p in sortedPaths) {
      out = out.replaceAll(p, '[REDACTED_EPHEMERAL_PATH]');
    }
    final sortedIds = ephemeralSessionIds
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toSet()
        .toList()
      ..sort((a, b) => b.length.compareTo(a.length));
    for (final id in sortedIds) {
      out = out.replaceAll(id, '[REDACTED_EPHEMERAL_ID]');
    }

    // 3. Ephemeral chat zero-trace patterns.
    out = out.replaceAll(_ephemeralPosixPathRe, '[REDACTED_EPHEMERAL_PATH]');
    out = out.replaceAll(_ephemeralWindowsPathRe, '[REDACTED_EPHEMERAL_PATH]');
    out = out.replaceAll(_ephemeralIdRe, '[REDACTED_EPHEMERAL_ID]');
    out = out.replaceAllMapped(
      _ephemeralLeaseRe,
      (m) => '${m.group(1)}[REDACTED_EPHEMERAL_LEASE]',
    );

    // 4. Authorization headers & Bearer tokens.
    out = out.replaceAllMapped(
      _authHeaderRe,
      (m) => '${m.group(1)}${m.group(2)} [REDACTED_TOKEN]',
    );
    out = out.replaceAllMapped(
      _bearerTokenRe,
      (m) => '${m.group(1)} [REDACTED_TOKEN]',
    );
    out = out.replaceAllMapped(_customAuthHeaderRe, (m) {
      final val = m.group(2)!;
      if (val.startsWith('[REDACTED')) return m.group(0)!;
      return '${m.group(1)}[REDACTED_TOKEN]';
    });

    // 5. Sensitive session & auth cookies delegated to active KernelAuthPolicy,
    // followed by a generic HTTP Cookie / Set-Cookie header safety pass.
    final resolvedAuthPolicy = authPolicy ?? kDefaultAgentKernel.authPolicy;
    out = resolvedAuthPolicy.redactSensitiveCookies(
      out,
      replacement: '[REDACTED_COOKIE]',
    );
    out = out.replaceAllMapped(_quotedCookieHeaderRe, (m) {
      final prefix = m.group(1)!;
      final doubleQuoted = m.group(2);
      if (doubleQuoted != null) {
        return '$prefix"${_scrubCookieHeaderValue(doubleQuoted)}"';
      }
      final singleQuoted = m.group(3)!;
      return "$prefix'${_scrubCookieHeaderValue(singleQuoted)}'";
    });
    out = out.replaceAllMapped(_rawCookieHeaderRe, (m) {
      return '${m.group(1)}${_scrubCookieHeaderValue(m.group(2)!)}';
    });

    // 6. URL userinfo & sensitive query parameters.
    out = out.replaceAllMapped(
      _urlUserInfoRe,
      (m) => '${m.group(1)}[REDACTED_CRED]@',
    );
    out = out.replaceAllMapped(_sensitiveQueryParamRe, (m) {
      final val = m.group(3)!;
      if (val.startsWith('[REDACTED')) return m.group(0)!;
      return '${m.group(1)}${m.group(2)}=[REDACTED]';
    });

    // 7. Common API keys & JWTs.
    out = out.replaceAll(_skApiKeyRe, '[REDACTED_API_KEY]');
    out = out.replaceAll(_githubTokenRe, '[REDACTED_API_KEY]');
    out = out.replaceAll(_googleApiKeyRe, '[REDACTED_API_KEY]');
    out = out.replaceAll(_slackTokenRe, '[REDACTED_API_KEY]');
    out = out.replaceAll(_awsAccessKeyRe, '[REDACTED_API_KEY]');
    out = out.replaceAll(_jwtRe, '[REDACTED_JWT]');

    // 8. JSON secret fields, named credential headers/kv & standalone `session=` / `token=` pairs.
    out = out.replaceAllMapped(_jsonSecretFieldRe, (m) {
      final val = m.group(2)!;
      if (val.startsWith('[REDACTED')) return m.group(0)!;
      return '${m.group(1)}[REDACTED]${m.group(3)}';
    });
    out = out.replaceAllMapped(_namedCredentialKvRe, (m) {
      final val = m.group(2)!;
      if (val.startsWith('[REDACTED')) return m.group(0)!;
      return '${m.group(1)}[REDACTED]';
    });
    out = out.replaceAllMapped(_kvSecretRe, (m) {
      final val = m.group(2)!;
      if (val.startsWith('[REDACTED')) return m.group(0)!;
      return '${m.group(1)}=[REDACTED]';
    });

    // 9. Public IPv4 addresses (keep loopback & private RFC1918 LAN intact here).
    if (maskPublicIps) {
      out = out.replaceAllMapped(_ipv4Re, (m) {
        final a = int.tryParse(m.group(1)!);
        final b = int.tryParse(m.group(2)!);
        final c = int.tryParse(m.group(3)!);
        final d = int.tryParse(m.group(4)!);
        if (a == null || b == null || c == null || d == null) return m.group(0)!;
        if (a > 255 || b > 255 || c > 255 || d > 255) return m.group(0)!;
        if (_isLoopbackOrPrivateOrReservedIpv4(a, b, c, d)) return m.group(0)!;
        return '$a.*.*.*';
      });
    }

    return out;
  }

  static String _scrubCookieHeaderValue(String value) {
    final trimmed = value.trim();
    if (trimmed.isEmpty || trimmed.startsWith('[REDACTED')) {
      return value;
    }
    if (!_cookiePairRe.hasMatch(value)) {
      return '[REDACTED_COOKIE]';
    }
    return value.replaceAllMapped(_cookiePairRe, (pair) {
      final name = pair.group(1)!;
      final rawVal = pair.group(2)!;
      if (rawVal.startsWith('[REDACTED')) return pair.group(0)!;
      if (_safeCookieKeys.contains(name.toLowerCase())) return pair.group(0)!;
      return '$name=[REDACTED_COOKIE]';
    });
  }

  /// Sanitizes a host display label so hostnames/IPs or tokens never leak raw.
  static String sanitizeHostLabel(String rawLabel) {
    final trimmed = rawLabel.trim();
    if (trimmed.isEmpty) return '(unnamed)';
    final scrubbed = redactText(trimmed);
    // If label itself looks like a URL or IP/domain, apply host masking.
    if (scrubbed.contains('://')) {
      return sanitizeHostAddress(scrubbed);
    }
    if (_looksLikeIpOrDomain(scrubbed)) {
      return _maskHost(scrubbed).masked;
    }
    return scrubbed;
  }

  /// Sanitizes a host connection address while preserving diagnostic structure
  /// (scheme, port, and loopback / private-lan / public-ip / domain scope).
  ///
  /// Strips any embedded userinfo, query string, fragment, and path secrets.
  static String sanitizeHostAddress(String rawAddress) {
    final trimmed = rawAddress.trim();
    if (trimmed.isEmpty) return '(未配置)';

    // Unix domain socket paths / schemes.
    if (trimmed.startsWith('uds://') ||
        trimmed.startsWith('unix://') ||
        trimmed.startsWith('/')) {
      final basename = trimmed.split('/').where((s) => s.isNotEmpty).lastOrNull;
      final safeName = basename == null ? 'socket' : redactText(basename);
      return 'uds://.../$safeName (uds)';
    }

    final parseInput =
        trimmed.contains('://') ? trimmed : 'http://$trimmed';
    final uri = Uri.tryParse(parseInput);
    if (uri == null || uri.host.isEmpty) {
      return '[REDACTED_ADDRESS]';
    }

    final scheme = trimmed.contains('://') ? uri.scheme.toLowerCase() : 'host';
    final portSuffix = uri.hasPort ? ':${uri.port}' : '';
    final masked = _maskHost(uri.host);
    final pathNote = uri.path.isNotEmpty && uri.path != '/' ? '/...' : '';
    return '$scheme://${masked.masked}$portSuffix$pathNote (${masked.scope})';
  }

  static ({String masked, String scope}) _maskHost(String rawHost) {
    final host = rawHost.trim().toLowerCase();
    if (host == 'localhost' || host == '127.0.0.1' || host == '::1') {
      return (masked: host, scope: 'loopback');
    }

    final ipv4 = _parseIpv4(host);
    if (ipv4 != null) {
      final (a, b, c, d) = ipv4;
      if (a == 127) {
        return (masked: '$a.$b.$c.$d', scope: 'loopback');
      }
      if (a == 10) {
        return (masked: '10.*.*.*', scope: 'private-lan');
      }
      if (a == 192 && b == 168) {
        return (masked: '192.168.*.*', scope: 'private-lan');
      }
      if (a == 172 && b >= 16 && b <= 31) {
        return (masked: '172.$b.*.*', scope: 'private-lan');
      }
      if (a == 169 && b == 254) {
        return (masked: '169.254.*.*', scope: 'link-local');
      }
      if (a == 100 && b >= 64 && b <= 127) {
        return (masked: '100.$b.*.*', scope: 'cgnat');
      }
      return (masked: '$a.*.*.*', scope: 'public-ip');
    }

    if (host.contains(':')) {
      return (masked: '[ipv6-redacted]', scope: 'ipv6');
    }

    final labels = host.split('.').where((s) => s.isNotEmpty).toList();
    if (labels.length >= 2 && labels.last == 'local') {
      final first = _maskLabel(labels.first);
      return (masked: '$first.local', scope: 'mdns');
    }
    if (labels.length >= 2) {
      final tld = labels.last;
      final head = _maskLabel(labels.first);
      if (labels.length == 2) {
        return (masked: '$head.$tld', scope: 'domain');
      }
      return (masked: '$head.***.$tld', scope: 'domain');
    }

    return (masked: _maskLabel(host), scope: 'host');
  }

  static String _maskLabel(String label) {
    if (label.length <= 2) return '***';
    return '${label[0]}***${label[label.length - 1]}';
  }

  static (int, int, int, int)? _parseIpv4(String host) {
    final parts = host.split('.');
    if (parts.length != 4) return null;
    final nums = <int>[];
    for (final p in parts) {
      final v = int.tryParse(p);
      if (v == null || v < 0 || v > 255) return null;
      nums.add(v);
    }
    return (nums[0], nums[1], nums[2], nums[3]);
  }

  static bool _isLoopbackOrPrivateOrReservedIpv4(int a, int b, int c, int d) {
    if (a == 0 || a == 127 || a == 10 || a == 255) return true;
    if (a == 192 && b == 168) return true;
    if (a == 172 && b >= 16 && b <= 31) return true;
    if (a == 169 && b == 254) return true;
    return false;
  }

  static bool _looksLikeIpOrDomain(String text) {
    if (text.contains(' ')) return false;
    if (_parseIpv4(text) != null) return true;
    return RegExp(r'^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+(?::\d+)?$').hasMatch(text);
  }
}
