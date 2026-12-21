import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../ui_adapter/mini_app_host_policy.dart';

/// Orientation reported by iOS native `deviceInfo()` for coordinate mapping.
enum IosScreenOrientation {
  portrait,
  portraitUpsideDown,
  landscapeLeft,
  landscapeRight,
  unknown;

  static IosScreenOrientation parse(Object? raw) {
    final value = raw?.toString().trim().toLowerCase() ?? '';
    switch (value) {
      case 'portrait':
        return IosScreenOrientation.portrait;
      case 'portraitupsidedown':
      case 'portrait_upside_down':
        return IosScreenOrientation.portraitUpsideDown;
      case 'landscapeleft':
      case 'landscape_left':
        return IosScreenOrientation.landscapeLeft;
      case 'landscaperight':
      case 'landscape_right':
        return IosScreenOrientation.landscapeRight;
      default:
        return IosScreenOrientation.unknown;
    }
  }

  bool get isLandscape =>
      this == IosScreenOrientation.landscapeLeft ||
      this == IosScreenOrientation.landscapeRight;
}

/// Logical/physical screen metrics from iOS `GbIosPhoneControlBridge.deviceInfo()`.
class IosDeviceDisplayMetrics {
  const IosDeviceDisplayMetrics({
    required this.logicalWidth,
    required this.logicalHeight,
    required this.scale,
    this.physicalWidth,
    this.physicalHeight,
    this.orientation = IosScreenOrientation.portrait,
  });

  final double logicalWidth;
  final double logicalHeight;
  final double scale;
  final double? physicalWidth;
  final double? physicalHeight;
  final IosScreenOrientation orientation;

  double get effectiveScale => (scale.isFinite && scale > 0) ? scale : 1.0;

  double get effectiveLogicalWidth {
    final w = (logicalWidth.isFinite && logicalWidth > 0) ? logicalWidth : 390.0;
    final h = (logicalHeight.isFinite && logicalHeight > 0) ? logicalHeight : 844.0;
    if (orientation.isLandscape && w < h) return h;
    if (!orientation.isLandscape && orientation != IosScreenOrientation.unknown && w > h) {
      return h;
    }
    return w;
  }

  double get effectiveLogicalHeight {
    final w = (logicalWidth.isFinite && logicalWidth > 0) ? logicalWidth : 390.0;
    final h = (logicalHeight.isFinite && logicalHeight > 0) ? logicalHeight : 844.0;
    if (orientation.isLandscape && w < h) return w;
    if (!orientation.isLandscape && orientation != IosScreenOrientation.unknown && w > h) {
      return w;
    }
    return h;
  }

  double get effectivePhysicalWidth =>
      (physicalWidth != null && physicalWidth!.isFinite && physicalWidth! > 0)
          ? physicalWidth!
          : effectiveLogicalWidth * effectiveScale;

  double get effectivePhysicalHeight =>
      (physicalHeight != null && physicalHeight!.isFinite && physicalHeight! > 0)
          ? physicalHeight!
          : effectiveLogicalHeight * effectiveScale;

  factory IosDeviceDisplayMetrics.fromDeviceInfo(Map<String, dynamic> map) {
    double? readNum(List<String> keys) {
      for (final k in keys) {
        final v = map[k];
        if (v is num && v.isFinite) return v.toDouble();
        if (v is String) {
          final parsed = double.tryParse(v);
          if (parsed != null && parsed.isFinite) return parsed;
        }
      }
      return null;
    }

    return IosDeviceDisplayMetrics(
      logicalWidth: readNum(const ['logicalWidth', 'width', 'screenWidth']) ?? 390.0,
      logicalHeight: readNum(const ['logicalHeight', 'height', 'screenHeight']) ?? 844.0,
      scale: readNum(const ['scale', 'screenScale', 'pixelRatio']) ?? 3.0,
      physicalWidth: readNum(const ['physicalWidth', 'nativeWidth']),
      physicalHeight: readNum(const ['physicalHeight', 'nativeHeight']),
      orientation: IosScreenOrientation.parse(map['orientation']),
    );
  }
}

/// 2D point in logical points or physical pixels.
class IosPoint {
  const IosPoint(this.x, this.y);

  final double x;
  final double y;

  Map<String, double> toJson() => <String, double>{'x': x, 'y': y};
}

/// Coordinate normalization utilities for OpenMinis iCTRL / WDA gestures.
class IosCoordinateNormalizer {
  const IosCoordinateNormalizer._();

  /// Converts normalized `[0.0, 1.0]` coordinates into clamped iOS logical points.
  static IosPoint normalizedToLogical(
    double nx,
    double ny,
    IosDeviceDisplayMetrics metrics,
  ) {
    final cx = nx.isFinite ? nx.clamp(0.0, 1.0) : 0.0;
    final cy = ny.isFinite ? ny.clamp(0.0, 1.0) : 0.0;
    return IosPoint(
      _round1(cx * metrics.effectiveLogicalWidth),
      _round1(cy * metrics.effectiveLogicalHeight),
    );
  }

  /// Converts physical pixel coordinates (e.g. from screenshot pixels) into iOS logical points.
  static IosPoint physicalToLogical(
    double px,
    double py,
    IosDeviceDisplayMetrics metrics,
  ) {
    final s = metrics.effectiveScale;
    return clampLogical(px / s, py / s, metrics);
  }

  /// Converts iOS logical points into physical pixels.
  static IosPoint logicalToPhysical(
    double lx,
    double ly,
    IosDeviceDisplayMetrics metrics,
  ) {
    final clamped = clampLogical(lx, ly, metrics);
    final s = metrics.effectiveScale;
    return IosPoint(_round1(clamped.x * s), _round1(clamped.y * s));
  }

  /// Clamps logical coordinates inside screen bounds.
  static IosPoint clampLogical(
    double x,
    double y,
    IosDeviceDisplayMetrics metrics,
  ) {
    final maxW = metrics.effectiveLogicalWidth;
    final maxH = metrics.effectiveLogicalHeight;
    final cx = x.isFinite ? x.clamp(0.0, maxW) : 0.0;
    final cy = y.isFinite ? y.clamp(0.0, maxH) : 0.0;
    return IosPoint(_round1(cx), _round1(cy));
  }

  static double _round1(double v) => (v * 10).roundToDouble() / 10;
}

/// Safe builder for iOS Shortcuts URL scheme (`shortcuts://run-shortcut`).
class IosShortcutUrlBuilder {
  const IosShortcutUrlBuilder._();

  static const int maxNameLength = 200;
  static const int maxInputLength = 8192;
  static final RegExp _controlChars = RegExp(r'[\x00-\x1F\x7F]');

  /// Encodes a query parameter value using strict RFC-3986 unreserved characters
  /// (`A-Z`, `a-z`, `0-9`, `-`, `.`, `_`, `~`), matching Swift's
  /// `GbIosShortcutUrlBuilder.percentEncodeQueryValue`.
  ///
  /// Spaces are encoded as `%20` (never `+`), and delimiters such as `&`, `=`, `#`, `+`
  /// are always percent-encoded so iOS Shortcuts decodes them accurately.
  static String percentEncodeQueryValue(String value) {
    final bytes = utf8.encode(value);
    final buffer = StringBuffer();
    for (final byte in bytes) {
      if (_isRfc3986Unreserved(byte)) {
        buffer.writeCharCode(byte);
      } else {
        buffer
          ..write('%')
          ..write(byte.toRadixString(16).toUpperCase().padLeft(2, '0'));
      }
    }
    return buffer.toString();
  }

  static bool _isRfc3986Unreserved(int byte) {
    return (byte >= 0x41 && byte <= 0x5A) || // A-Z
        (byte >= 0x61 && byte <= 0x7A) || // a-z
        (byte >= 0x30 && byte <= 0x39) || // 0-9
        byte == 0x2D || // -
        byte == 0x2E || // .
        byte == 0x5F || // _
        byte == 0x7E; // ~
  }

  /// Constructs a strictly percent-encoded `shortcuts://run-shortcut` URI.
  /// Throws [ArgumentError] on empty/control-char/oversized names or invalid payloads.
  static Uri build({
    required String name,
    String? inputText,
  }) {
    final trimmedName = name.trim();
    if (trimmedName.isEmpty) {
      throw ArgumentError.value(name, 'name', '快捷指令名称不能为空');
    }
    if (trimmedName.length > maxNameLength) {
      throw ArgumentError.value(
        name,
        'name',
        '快捷指令名称长度不能超过 $maxNameLength 个字符',
      );
    }
    if (_controlChars.hasMatch(trimmedName)) {
      throw ArgumentError.value(name, 'name', '快捷指令名称包含非法控制字符');
    }
    if (trimmedName.contains('://')) {
      throw ArgumentError.value(name, 'name', '快捷指令名称不允许包含 URL 协议前缀');
    }

    final encodedName = percentEncodeQueryValue(trimmedName);
    if (inputText == null || inputText.isEmpty) {
      return Uri.parse('shortcuts://run-shortcut?name=$encodedName');
    }
    if (inputText.length > maxInputLength) {
      throw ArgumentError.value(
        inputText,
        'inputText',
        '快捷指令输入文本长度不能超过 $maxInputLength 个字符',
      );
    }
    // Allow \n and \t inside text payload, but reject NUL and other C0/DEL control bytes.
    if (RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]').hasMatch(inputText)) {
      throw ArgumentError.value(inputText, 'inputText', '快捷指令输入包含非法控制字符');
    }
    final encodedText = percentEncodeQueryValue(inputText);
    return Uri.parse(
      'shortcuts://run-shortcut?name=$encodedName&input=text&text=$encodedText',
    );
  }
}

/// Decision outcome from [IosPhoneSafetyGate].
enum IosSafetyAction {
  allow,
  requireConfirm,
  block,
}

/// Structured result of an [IosPhoneSafetyGate] evaluation.
class IosSafetyDecision {
  const IosSafetyDecision({
    required this.action,
    required this.code,
    required this.reason,
    required this.actionType,
    this.target = '',
    this.matchedRule = '',
    required this.timestamp,
  });

  final IosSafetyAction action;
  final String code;
  final String reason;
  final String actionType;
  final String target;
  final String matchedRule;
  final DateTime timestamp;

  bool get isAllowed => action == IosSafetyAction.allow;
  bool get isBlocked => action == IosSafetyAction.block;
  bool get requiresConfirmation => action == IosSafetyAction.requireConfirm;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'action': action.name,
        'code': code,
        'reason': reason,
        'actionType': actionType,
        'target': target,
        'matchedRule': matchedRule,
        'timestamp': timestamp.toIso8601String(),
      };
}

/// Callback invoked when [IosPhoneSafetyGate] marks an operation as high-risk.
/// Return `true` only after explicit user confirmation; returning `false` or throwing fails closed.
typedef IosSafetyConfirmCallback = Future<bool> Function(IosSafetyDecision decision);

/// Fail-closed SafetyGate aligned with GrassBag Android SafetyGate.
///
/// Guards:
/// - Dangerous URL schemes (`javascript:`, `file:`, `data:`, `vbscript:`, `itms-services:`, etc.)
/// - Hard-protected banking/wallet/system settings Bundle IDs
/// - High-risk payment / deletion / password / OTP / message-sending keywords with confirm hook
class IosPhoneSafetyGate {
  IosPhoneSafetyGate({
    this.onConfirmHighRisk,
    Set<String>? allowedCustomUrlSchemes,
    Set<String>? extraBlockedBundleIds,
    this.maxAuditEntries = 200,
  })  : allowedCustomUrlSchemes = Set<String>.unmodifiable(
          (allowedCustomUrlSchemes ?? defaultAllowedCustomUrlSchemes)
              .map((s) => s.trim().toLowerCase()),
        ),
        extraBlockedBundleIds = Set<String>.unmodifiable(
          (extraBlockedBundleIds ?? const <String>{})
              .map((s) => s.trim().toLowerCase()),
        );

  final IosSafetyConfirmCallback? onConfirmHighRisk;
  final Set<String> allowedCustomUrlSchemes;
  final Set<String> extraBlockedBundleIds;
  final int maxAuditEntries;

  final List<IosSafetyDecision> _auditLog = <IosSafetyDecision>[];

  List<IosSafetyDecision> get auditLog => List<IosSafetyDecision>.unmodifiable(_auditLog);

  static const Set<String> dangerousUrlSchemes = <String>{
    'javascript',
    'file',
    'data',
    'vbscript',
    'blob',
    'about',
    'itms-services',
    'ftp',
    'sftp',
    'ssh',
    'telnet',
    'ldap',
    'jar',
    'chrome',
    'edge',
  };

  static const Set<String> defaultAllowedCustomUrlSchemes = <String>{
    'https',
    'http',
    'shortcuts',
    'maps',
    'calshow',
    'mobilenotes',
    'x-apple-reminderkit',
    'weixin',
    'mqq',
    'bilibili',
    'zhihu',
    'amapuri',
    'iosamap',
    'baidumap',
  };

  static const Set<String> hardBlockedBundleIds = <String>{
    'com.apple.passbook',
    'com.apple.preferences',
    'com.alipay.iphoneclient',
    'com.unionpay.chsp',
    'com.icbc.iphoneclient',
    'com.cmbchina.mpb',
    'com.ccb.ccbmobilebank',
    'com.boc.bocmbci',
    'com.abchina.ebank',
    'com.bankcomm.maidanba',
    'com.pingan.paces.ccms',
    'com.paypal.ppclient',
  };

  static const List<String> hardBlockedBundlePatterns = <String>[
    'mobilebank',
    'ebank',
    'unionpay',
    'wallet',
    'alipay',
  ];

  static const Set<String> highRiskBundleIds = <String>{
    'com.tencent.xin',
    'com.tencent.mqq',
    'com.apple.mobilesms',
    'ph.telegra.telegraph',
    'net.whatsapp.whatsapp',
    'com.atebits.tweetie2',
  };

  static final List<RegExp> highRiskKeywordPatterns = <RegExp>[
    RegExp(r'(支付|付款|转账|提现|下单|立即购买|确认购买|充值|免密|刷脸支付)'),
    RegExp(r'(密码|验证码|口令|交易密码|支付密码|动态码)'),
    RegExp(r'(删除|清空|卸载|注销账号|永久删除|抹掉)'),
    RegExp(r'(发送消息|立即发送|群发|发给|发送邮件|发短信)'),
    RegExp(
      r'\b(pay|payment|transfer|wire|checkout|purchase|password|passcode|otp|2fa|delete|erase|uninstall|reset\s+all|send\s+message|send\s+sms)\b',
      caseSensitive: false,
    ),
  ];

  static final RegExp _schemeRegex = RegExp(r'^[a-zA-Z][a-zA-Z0-9+\-.]*$');

  IosSafetyDecision _record(IosSafetyDecision decision) {
    _auditLog.add(decision);
    if (_auditLog.length > maxAuditEntries) {
      _auditLog.removeRange(0, _auditLog.length - maxAuditEntries);
    }
    return decision;
  }

  /// Evaluates whether a URL / Deep Link is safe to open.
  IosSafetyDecision evaluateUrl(String rawUrl, {String actionType = 'open_url'}) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) {
      return _record(IosSafetyDecision(
        action: IosSafetyAction.block,
        code: 'empty_url',
        reason: 'URL 不能为空',
        actionType: actionType,
        target: rawUrl,
        matchedRule: 'url.non_empty',
        timestamp: DateTime.now().toUtc(),
      ));
    }
    if (RegExp(r'[\x00-\x1F\x7F]').hasMatch(trimmed)) {
      return _record(IosSafetyDecision(
        action: IosSafetyAction.block,
        code: 'url_control_chars',
        reason: 'URL 包含非法控制字符，已拦截',
        actionType: actionType,
        target: trimmed,
        matchedRule: 'url.control_chars',
        timestamp: DateTime.now().toUtc(),
      ));
    }
    if (RegExp(r'%(?![0-9a-fA-F]{2})').hasMatch(trimmed)) {
      return _record(IosSafetyDecision(
        action: IosSafetyAction.block,
        code: 'invalid_url_encoding',
        reason: 'URL 包含畸形或非法的百分号编码，已按 fail-closed 原则拦截',
        actionType: actionType,
        target: trimmed,
        matchedRule: 'url.percent_encoding',
        timestamp: DateTime.now().toUtc(),
      ));
    }

    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme || !_schemeRegex.hasMatch(uri.scheme)) {
      return _record(IosSafetyDecision(
        action: IosSafetyAction.block,
        code: 'invalid_url_scheme',
        reason: 'URL 缺少合法协议头，已拦截',
        actionType: actionType,
        target: trimmed,
        matchedRule: 'url.scheme_syntax',
        timestamp: DateTime.now().toUtc(),
      ));
    }

    final scheme = uri.scheme.toLowerCase();
    if (dangerousUrlSchemes.contains(scheme)) {
      return _record(IosSafetyDecision(
        action: IosSafetyAction.block,
        code: 'dangerous_url_scheme',
        reason: '安全护栏已拦截危险协议：$scheme:',
        actionType: actionType,
        target: trimmed,
        matchedRule: 'url.dangerous_scheme:$scheme',
        timestamp: DateTime.now().toUtc(),
      ));
    }

    if (scheme == 'tel' || scheme == 'sms' || scheme == 'mailto' || scheme == 'facetime') {
      return _record(IosSafetyDecision(
        action: IosSafetyAction.requireConfirm,
        code: 'sensitive_comm_scheme',
        reason: '唤起通信协议 $scheme: 需要人工确认',
        actionType: actionType,
        target: trimmed,
        matchedRule: 'url.comm_scheme:$scheme',
        timestamp: DateTime.now().toUtc(),
      ));
    }

    if (!allowedCustomUrlSchemes.contains(scheme)) {
      return _record(IosSafetyDecision(
        action: IosSafetyAction.block,
        code: 'unlisted_url_scheme',
        reason: '未在安全白名单中的 URL 协议：$scheme:',
        actionType: actionType,
        target: trimmed,
        matchedRule: 'url.scheme_allowlist:$scheme',
        timestamp: DateTime.now().toUtc(),
      ));
    }

    if (scheme == 'http' || scheme == 'https') {
      if (uri.host.trim().isEmpty) {
        return _record(IosSafetyDecision(
          action: IosSafetyAction.block,
          code: 'missing_http_host',
          reason: 'HTTP(S) 链接缺少主机名，已拦截',
          actionType: actionType,
          target: trimmed,
          matchedRule: 'url.http_host',
          timestamp: DateTime.now().toUtc(),
        ));
      }
    }

    final String decodedPath;
    final Map<String, List<String>> decodedQueryParams;
    final String decodedFragment;
    try {
      decodedPath = Uri.decodeComponent(uri.path);
      decodedQueryParams = uri.queryParametersAll;
      decodedFragment = uri.hasFragment ? Uri.decodeComponent(uri.fragment) : '';
    } on ArgumentError {
      return _record(IosSafetyDecision(
        action: IosSafetyAction.block,
        code: 'invalid_url_encoding',
        reason: 'URL 包含非法的百分号编码，已按 fail-closed 原则拦截',
        actionType: actionType,
        target: trimmed,
        matchedRule: 'url.percent_encoding',
        timestamp: DateTime.now().toUtc(),
      ));
    } on FormatException {
      return _record(IosSafetyDecision(
        action: IosSafetyAction.block,
        code: 'invalid_url_encoding',
        reason: 'URL 包含非法的 UTF-8 百分号编码序列，已按 fail-closed 原则拦截',
        actionType: actionType,
        target: trimmed,
        matchedRule: 'url.percent_encoding',
        timestamp: DateTime.now().toUtc(),
      ));
    }

    if (scheme == 'shortcuts') {
      final shortcutNames = decodedQueryParams['name'];
      final shortcutName =
          (shortcutNames != null && shortcutNames.isNotEmpty) ? shortcutNames.last : null;
      if (uri.host.toLowerCase() != 'run-shortcut' ||
          (shortcutName?.trim().isEmpty ?? true)) {
        return _record(IosSafetyDecision(
          action: IosSafetyAction.block,
          code: 'invalid_shortcut_url',
          reason: '仅允许标准 shortcuts://run-shortcut?name=... 格式',
          actionType: actionType,
          target: trimmed,
          matchedRule: 'url.shortcut_format',
          timestamp: DateTime.now().toUtc(),
        ));
      }
    }

    String? matchedKeyword = _matchHighRiskKeyword(trimmed);
    matchedKeyword ??= _matchHighRiskKeyword(decodedPath);
    if (matchedKeyword == null) {
      for (final entry in decodedQueryParams.entries) {
        matchedKeyword = _matchHighRiskKeyword(entry.key);
        if (matchedKeyword != null) break;
        for (final value in entry.value) {
          matchedKeyword = _matchHighRiskKeyword(value);
          if (matchedKeyword != null) break;
        }
        if (matchedKeyword != null) break;
      }
    }
    if (matchedKeyword == null && decodedFragment.isNotEmpty) {
      matchedKeyword = _matchHighRiskKeyword(decodedFragment);
    }
    if (matchedKeyword != null) {
      return _record(IosSafetyDecision(
        action: IosSafetyAction.requireConfirm,
        code: 'high_risk_url_keyword',
        reason: '链接包含高风险关键词（$matchedKeyword），需要人工确认',
        actionType: actionType,
        target: trimmed,
        matchedRule: 'keyword:$matchedKeyword',
        timestamp: DateTime.now().toUtc(),
      ));
    }

    return _record(IosSafetyDecision(
      action: IosSafetyAction.allow,
      code: 'ok',
      reason: '安全校验通过',
      actionType: actionType,
      target: trimmed,
      matchedRule: 'url.allow',
      timestamp: DateTime.now().toUtc(),
    ));
  }

  /// Evaluates launching or interacting with an iOS Bundle ID.
  IosSafetyDecision evaluateBundleId(
    String bundleId, {
    String actionType = 'launch_app',
  }) {
    final normalized = bundleId.trim().toLowerCase();
    if (normalized.isEmpty) {
      return _record(IosSafetyDecision(
        action: IosSafetyAction.block,
        code: 'empty_bundle_id',
        reason: 'Bundle ID 不能为空',
        actionType: actionType,
        target: bundleId,
        matchedRule: 'bundle.non_empty',
        timestamp: DateTime.now().toUtc(),
      ));
    }
    if (!RegExp(r'^[a-z0-9][a-z0-9._-]{1,127}$').hasMatch(normalized)) {
      return _record(IosSafetyDecision(
        action: IosSafetyAction.block,
        code: 'invalid_bundle_id',
        reason: 'Bundle ID 格式不合法：$bundleId',
        actionType: actionType,
        target: bundleId,
        matchedRule: 'bundle.syntax',
        timestamp: DateTime.now().toUtc(),
      ));
    }

    if (hardBlockedBundleIds.contains(normalized) ||
        extraBlockedBundleIds.contains(normalized) ||
        hardBlockedBundlePatterns.any((p) => normalized.contains(p))) {
      return _record(IosSafetyDecision(
        action: IosSafetyAction.block,
        code: 'protected_bundle_id',
        reason: '安全护栏禁止自动操控金融、支付或系统设置应用：$bundleId',
        actionType: actionType,
        target: bundleId,
        matchedRule: 'bundle.hard_block:$normalized',
        timestamp: DateTime.now().toUtc(),
      ));
    }

    if (highRiskBundleIds.contains(normalized)) {
      return _record(IosSafetyDecision(
        action: IosSafetyAction.requireConfirm,
        code: 'high_risk_bundle_id',
        reason: '操控通讯/社交应用（$bundleId）需要人工确认',
        actionType: actionType,
        target: bundleId,
        matchedRule: 'bundle.high_risk:$normalized',
        timestamp: DateTime.now().toUtc(),
      ));
    }

    return _record(IosSafetyDecision(
      action: IosSafetyAction.allow,
      code: 'ok',
      reason: '安全校验通过',
      actionType: actionType,
      target: bundleId,
      matchedRule: 'bundle.allow',
      timestamp: DateTime.now().toUtc(),
    ));
  }

  /// Evaluates a UI interaction (tap/type/shortcut) against high-risk keywords and bundle rules.
  IosSafetyDecision evaluateInteraction({
    required String actionType,
    String? text,
    String? elementLabel,
    String? bundleId,
  }) {
    if (bundleId != null && bundleId.trim().isNotEmpty) {
      final bundleDecision = evaluateBundleId(bundleId, actionType: actionType);
      if (!bundleDecision.isAllowed) {
        return bundleDecision;
      }
    }

    final combined = <String>[
      if (elementLabel != null && elementLabel.trim().isNotEmpty) elementLabel.trim(),
      if (text != null && text.trim().isNotEmpty) text.trim(),
    ].join(' ');

    final matched = _matchHighRiskKeyword(combined);
    if (matched != null) {
      return _record(IosSafetyDecision(
        action: IosSafetyAction.requireConfirm,
        code: 'high_risk_keyword',
        reason: '检测到高风险操作关键词「$matched」，需人工确认后才能继续',
        actionType: actionType,
        target: combined.length > 80 ? '${combined.substring(0, 80)}…' : combined,
        matchedRule: 'keyword:$matched',
        timestamp: DateTime.now().toUtc(),
      ));
    }

    return _record(IosSafetyDecision(
      action: IosSafetyAction.allow,
      code: 'ok',
      reason: '安全校验通过',
      actionType: actionType,
      target: combined.length > 80 ? '${combined.substring(0, 80)}…' : combined,
      matchedRule: 'interaction.allow',
      timestamp: DateTime.now().toUtc(),
    ));
  }

  /// Enforces [decision] fail-closed:
  /// - `allow` -> returns `decision`
  /// - `block` -> returns `decision` (denied)
  /// - `requireConfirm` -> invokes [onConfirmHighRisk]; if absent, returns `false`, or throws -> converts to `block`!
  Future<IosSafetyDecision> enforce(IosSafetyDecision decision) async {
    if (decision.isAllowed || decision.isBlocked) {
      return decision;
    }
    final hook = onConfirmHighRisk;
    if (hook == null) {
      return _record(IosSafetyDecision(
        action: IosSafetyAction.block,
        code: 'confirmation_unavailable',
        reason: '${decision.reason}（未配置人工确认通道，已按 fail-closed 原则自动拦截）',
        actionType: decision.actionType,
        target: decision.target,
        matchedRule: '${decision.matchedRule}:fail_closed',
        timestamp: DateTime.now().toUtc(),
      ));
    }
    try {
      final approved = await hook(decision);
      if (approved) {
        return _record(IosSafetyDecision(
          action: IosSafetyAction.allow,
          code: 'confirmed_by_user',
          reason: '已获人工确认放行',
          actionType: decision.actionType,
          target: decision.target,
          matchedRule: '${decision.matchedRule}:confirmed',
          timestamp: DateTime.now().toUtc(),
        ));
      }
      return _record(IosSafetyDecision(
        action: IosSafetyAction.block,
        code: 'user_rejected',
        reason: '用户已拒绝高风险操作：${decision.reason}',
        actionType: decision.actionType,
        target: decision.target,
        matchedRule: '${decision.matchedRule}:rejected',
        timestamp: DateTime.now().toUtc(),
      ));
    } catch (_) {
      return _record(IosSafetyDecision(
        action: IosSafetyAction.block,
        code: 'confirmation_error',
        reason: '高风险确认回调异常，已按 fail-closed 原则拦截',
        actionType: decision.actionType,
        target: decision.target,
        matchedRule: '${decision.matchedRule}:confirm_error',
        timestamp: DateTime.now().toUtc(),
      ));
    }
  }

  String? _matchHighRiskKeyword(String input) {
    if (input.trim().isEmpty) return null;
    for (final pattern in highRiskKeywordPatterns) {
      final m = pattern.firstMatch(input);
      if (m != null) {
        return m.group(0);
      }
    }
    return null;
  }
}

/// Hardware/system buttons supported by OpenMinis iCTRL / WDA.
enum IosHardwareButton {
  home('home'),
  volumeUp('volume_up'),
  volumeDown('volume_down'),
  lock('lock'),
  siri('siri');

  const IosHardwareButton(this.wireName);
  final String wireName;
}

/// Configuration for [IosIctrlClient].
class IosIctrlConfig {
  const IosIctrlConfig({
    this.baseUrl = 'http://127.0.0.1:8200',
    this.rpcPath = '/rpc',
    this.pairingToken = '',
    this.timeout = const Duration(seconds: 15),
    this.allowNonLoopback = false,
    this.maxResponseBytes = defaultMaxResponseBytes,
  });

  /// Default strict upper bound (16 MiB) for a single JSON-RPC HTTP response body.
  static const int defaultMaxResponseBytes = 16 * 1024 * 1024;

  final String baseUrl;
  final String rpcPath;
  final String pairingToken;
  final Duration timeout;
  final bool allowNonLoopback;
  final int maxResponseBytes;

  IosIctrlConfig copyWith({
    String? baseUrl,
    String? rpcPath,
    String? pairingToken,
    Duration? timeout,
    bool? allowNonLoopback,
    int? maxResponseBytes,
  }) {
    return IosIctrlConfig(
      baseUrl: baseUrl ?? this.baseUrl,
      rpcPath: rpcPath ?? this.rpcPath,
      pairingToken: pairingToken ?? this.pairingToken,
      timeout: timeout ?? this.timeout,
      allowNonLoopback: allowNonLoopback ?? this.allowNonLoopback,
      maxResponseBytes: maxResponseBytes ?? this.maxResponseBytes,
    );
  }
}

/// Parsed screenshot payload returned by `iCTRL` `screenshot`.
class IosIctrlScreenshot {
  const IosIctrlScreenshot({
    required this.base64Data,
    required this.mimeType,
    this.width,
    this.height,
  });

  final String base64Data;
  final String mimeType;
  final int? width;
  final int? height;

  factory IosIctrlScreenshot.fromJson(Map<String, dynamic> map) {
    final raw = (map['base64'] ?? map['data'] ?? map['image'] ?? '').toString();
    final mime = (map['mimeType'] ?? map['mime_type'] ?? map['format'] ?? 'image/png')
        .toString();
    final normalizedMime = mime.contains('/') ? mime : 'image/${mime.toLowerCase()}';
    return IosIctrlScreenshot(
      base64Data: raw,
      mimeType: normalizedMime,
      width: (map['width'] as num?)?.toInt(),
      height: (map['height'] as num?)?.toInt(),
    );
  }
}

/// Pairing & reachability status snapshot for `iCTRL`.
class IosIctrlStatus {
  const IosIctrlStatus({
    required this.reachable,
    required this.paired,
    required this.needsPairing,
    this.version = '',
    this.bundleId = '',
    this.raw = const <String, dynamic>{},
    this.guidance = '',
  });

  final bool reachable;
  final bool paired;
  final bool needsPairing;
  final String version;
  final String bundleId;
  final Map<String, dynamic> raw;
  final String guidance;
}

/// Unified response wrapper returned by every [IosIctrlClient] call.
class IosIctrlResponse<T> {
  const IosIctrlResponse._({
    required this.ok,
    this.data,
    this.errorCode = '',
    this.errorMessage = '',
    this.guidance = '',
    this.httpStatus,
    this.rpcId,
    this.safetyDecision,
  });

  factory IosIctrlResponse.success(
    T data, {
    int? httpStatus,
    String? rpcId,
    IosSafetyDecision? safetyDecision,
  }) {
    return IosIctrlResponse<T>._(
      ok: true,
      data: data,
      httpStatus: httpStatus,
      rpcId: rpcId,
      safetyDecision: safetyDecision,
    );
  }

  factory IosIctrlResponse.failure({
    required String errorCode,
    required String errorMessage,
    String guidance = '',
    int? httpStatus,
    String? rpcId,
    IosSafetyDecision? safetyDecision,
  }) {
    return IosIctrlResponse<T>._(
      ok: false,
      errorCode: errorCode,
      errorMessage: errorMessage,
      guidance: guidance,
      httpStatus: httpStatus,
      rpcId: rpcId,
      safetyDecision: safetyDecision,
    );
  }

  final bool ok;
  final T? data;
  final String errorCode;
  final String errorMessage;
  final String guidance;
  final int? httpStatus;
  final String? rpcId;
  final IosSafetyDecision? safetyDecision;
}

/// Hostname resolver used for fail-closed DNS SSRF checks when connecting to
/// non-loopback domain endpoints.
typedef IosIctrlHostResolver = Future<List<InternetAddress>> Function(
  String host,
);

/// OpenMinis/iCTRL & WDA JSON-RPC 2.0 over HTTP client for iOS cross-app phone control.
///
/// Default endpoint: `http://127.0.0.1:8200/rpc`.
/// All mutating/navigation actions pass through [safetyGate] before leaving the process.
class IosIctrlClient {
  IosIctrlClient({
    IosIctrlConfig config = const IosIctrlConfig(),
    IosPhoneSafetyGate? safetyGate,
    HttpClient? httpClient,
    IosIctrlHostResolver? hostResolver,
  })  : _config = config,
        safetyGate = safetyGate ?? IosPhoneSafetyGate(),
        _httpClient = httpClient ?? HttpClient(),
        _ownsHttpClient = httpClient == null,
        _hostResolver = hostResolver ?? InternetAddress.lookup {
    if (_ownsHttpClient) {
      _httpClient.connectionTimeout = config.timeout;
      _httpClient.findProxy = _resolveProxyForUri;
    }
  }

  static final RegExp _whitespaceRegex = RegExp(r'\s');

  static const String notRunningGuidance =
      '未检测到本机 iCTRL 服务（默认 http://127.0.0.1:8200）。'
      '请先通过 Xcode/SideStore 启动 OpenMinis iCTRL XCUITest Runner 并完成配对握手；'
      '无需跨应用点击时，仍可直接使用零配置原生能力（快捷指令、Deep Link、剪贴板、日历与提醒）。';

  static const String pairingRequiredGuidance =
      'iCTRL 服务已响应，但配对令牌未通过校验。'
      '请在 iCTRL 页面复制最新配对 Token 后重试握手。';

  IosIctrlConfig _config;
  final IosPhoneSafetyGate safetyGate;
  final HttpClient _httpClient;
  final bool _ownsHttpClient;
  final IosIctrlHostResolver _hostResolver;
  int _nextRpcId = 1;

  IosIctrlConfig get config => _config;

  void updateConfig(IosIctrlConfig next) {
    _config = next;
    if (_ownsHttpClient) {
      _httpClient.connectionTimeout = next.timeout;
    }
  }

  void close({bool force = false}) {
    if (_ownsHttpClient) {
      _httpClient.close(force: force);
    }
  }

  static String _resolveProxyForUri(Uri uri) {
    if (_isLoopbackProxyHost(uri.host)) {
      return 'DIRECT';
    }
    return HttpClient.findProxyFromEnvironment(uri);
  }

  static bool _isLoopbackProxyHost(String rawHost) {
    if (isMiniAppLoopbackHostPolicy(rawHost)) {
      return true;
    }
    final ip = tryParseMiniAppIpLiteral(rawHost);
    if (ip == null) {
      return false;
    }
    return ip.isIpv6
        ? isMiniAppUnspecifiedIpv6Bytes(ip.bytes)
        : isMiniAppUnspecifiedIpv4Bytes(ip.bytes);
  }

  static bool _isBlockedResolvedAddress(InternetAddress address) {
    final raw = address.rawAddress;
    if (address.type == InternetAddressType.IPv4 && raw.length == 4) {
      return isMiniAppLinkLocalIpv4Bytes(raw);
    }
    if (address.type == InternetAddressType.IPv6 && raw.length == 16) {
      return isMiniAppLinkLocalIpv6Bytes(raw);
    }
    // Fail closed on unexpected/malformed address lengths or types.
    return true;
  }

  Uri? _resolveEndpointUri(String path) {
    final rawBase = _config.baseUrl;
    if (hasMiniAppUnsafeUrlCharacters(rawBase) ||
        hasMiniAppUnsafeUrlCharacters(path) ||
        _whitespaceRegex.hasMatch(path)) {
      return null;
    }
    final trimmedBase = rawBase.trim();
    if (trimmedBase.isEmpty ||
        _whitespaceRegex.hasMatch(trimmedBase) ||
        hasMiniAppAuthorityUserInfo(trimmedBase)) {
      return null;
    }
    final base = Uri.tryParse(trimmedBase);
    if (base == null || (base.scheme != 'http' && base.scheme != 'https')) {
      return null;
    }
    final rawHost = base.host.trim();
    if (rawHost.isEmpty || base.userInfo.isNotEmpty) {
      return null;
    }
    if (isMiniAppCloudMetadataOrLinkLocalHost(rawHost)) {
      return null;
    }
    final isLoopback = isMiniAppLoopbackHostPolicy(rawHost);
    if (!isLoopback && !_config.allowNonLoopback) {
      return null;
    }
    final normalizedPath = path.startsWith('/') ? path : '/$path';
    return base.replace(path: normalizedPath, query: null, fragment: null);
  }

  Future<IosIctrlResponse<Map<String, dynamic>>?> _validateRemoteDomainDns(
    String rawHost, {
    required Duration Function() remainingTimeout,
    required String rpcId,
  }) async {
    if (!_config.allowNonLoopback ||
        isMiniAppLoopbackHostPolicy(rawHost) ||
        tryParseMiniAppIpLiteral(rawHost) != null) {
      return null;
    }

    final lookupHost = normalizeMiniAppHostLiteral(rawHost);
    if (lookupHost.isEmpty) {
      return IosIctrlResponse<Map<String, dynamic>>.failure(
        errorCode: 'ictrl_blocked_host',
        errorMessage: 'iCTRL 远程域名无效，已按 fail-closed 原则拦截',
        guidance: '请检查 iCTRL 远程地址，避免使用无效或指向链路本地/云元数据服务的域名。',
        rpcId: rpcId,
      );
    }

    final List<InternetAddress> addresses;
    try {
      addresses = await _hostResolver(lookupHost).timeout(remainingTimeout());
    } catch (_) {
      return IosIctrlResponse<Map<String, dynamic>>.failure(
        errorCode: 'ictrl_blocked_host',
        errorMessage: 'iCTRL 远程域名 DNS 解析失败，已按 fail-closed 原则拦截：$lookupHost',
        guidance: '请确认远程 iCTRL 域名可正常解析，且未指向云元数据或链路本地网段。',
        rpcId: rpcId,
      );
    }

    if (addresses.isEmpty) {
      return IosIctrlResponse<Map<String, dynamic>>.failure(
        errorCode: 'ictrl_blocked_host',
        errorMessage: 'iCTRL 远程域名 DNS 解析结果为空，已按 fail-closed 原则拦截：$lookupHost',
        guidance: '请确认远程 iCTRL 域名可解析到可信局域网或业务地址。',
        rpcId: rpcId,
      );
    }

    for (final addr in addresses) {
      if (_isBlockedResolvedAddress(addr)) {
        return IosIctrlResponse<Map<String, dynamic>>.failure(
          errorCode: 'ictrl_blocked_host',
          errorMessage:
              'iCTRL 远程域名解析命中链路本地或云元数据保留地址（$lookupHost -> ${addr.address}），已按 fail-closed 原则拦截',
          guidance: '为防止 SSRF 与配对令牌外泄，禁止连接解析至链路本地或云元数据网段的远程域名。',
          rpcId: rpcId,
        );
      }
    }

    return null;
  }

  Future<String> _readResponseBodyWithLimit(
    HttpClientResponse response, {
    required int maxBytes,
    required Duration Function() remainingTimeout,
  }) async {
    if (response.contentLength > maxBytes) {
      await response.listen((_) {}).cancel();
      throw _ResponseTooLargeException(
        limitBytes: maxBytes,
        observedBytes: response.contentLength,
        httpStatus: response.statusCode,
      );
    }

    final remaining = remainingTimeout();
    final completer = Completer<String>();
    final builder = BytesBuilder(copy: false);
    var totalBytes = 0;
    late final StreamSubscription<List<int>> sub;
    Timer? timer;

    void fail(Object error, [StackTrace? stackTrace]) {
      if (completer.isCompleted) return;
      timer?.cancel();
      unawaited(sub.cancel().catchError((_) {}));
      completer.completeError(error, stackTrace ?? StackTrace.current);
    }

    timer = Timer(remaining, () {
      fail(TimeoutException('iCTRL response body timeout', _config.timeout));
    });

    sub = response.listen(
      (chunk) {
        if (completer.isCompleted) return;
        totalBytes += chunk.length;
        if (totalBytes > maxBytes) {
          fail(
            _ResponseTooLargeException(
              limitBytes: maxBytes,
              observedBytes: totalBytes,
              httpStatus: response.statusCode,
            ),
          );
          return;
        }
        builder.add(chunk);
      },
      onError: (Object error, StackTrace stackTrace) {
        fail(error, stackTrace);
      },
      onDone: () {
        if (completer.isCompleted) return;
        timer?.cancel();
        try {
          completer.complete(utf8.decode(builder.takeBytes()));
        } catch (e, st) {
          completer.completeError(e, st);
        }
      },
      cancelOnError: true,
    );

    return completer.future;
  }

  Future<IosIctrlResponse<Map<String, dynamic>>> callRpc(
    String method, [
    Map<String, dynamic> params = const <String, dynamic>{},
  ]) async {
    final uri = _resolveEndpointUri(_config.rpcPath);
    if (uri == null) {
      return IosIctrlResponse<Map<String, dynamic>>.failure(
        errorCode: 'invalid_endpoint',
        errorMessage: 'iCTRL 地址不合法或非本机回环地址：${_config.baseUrl}',
        guidance: '请使用本机回环地址（如 http://127.0.0.1:8200），或在可信局域网显式开启 allowNonLoopback。',
      );
    }

    final rpcId = 'gb-ictrl-${_nextRpcId++}';
    final payload = jsonEncode(<String, dynamic>{
      'jsonrpc': '2.0',
      'id': rpcId,
      'method': method,
      'params': params,
    });

    final totalTimeout = _config.timeout;
    final effectiveMaxBytes = _config.maxResponseBytes > 0
        ? _config.maxResponseBytes
        : IosIctrlConfig.defaultMaxResponseBytes;
    final stopwatch = Stopwatch()..start();

    Duration remainingTimeout() {
      final remaining = totalTimeout - stopwatch.elapsed;
      if (remaining <= Duration.zero) {
        throw TimeoutException('iCTRL total timeout exceeded', totalTimeout);
      }
      return remaining;
    }

    HttpClientRequest? request;
    void abortRequest() {
      try {
        request?.abort();
      } catch (_) {
        // Best-effort abort to release underlying socket immediately.
      }
    }

    try {
      final dnsBlocked = await _validateRemoteDomainDns(
        uri.host,
        remainingTimeout: remainingTimeout,
        rpcId: rpcId,
      );
      if (dnsBlocked != null) {
        return dnsBlocked;
      }

      final openFuture = _httpClient.postUrl(uri);
      try {
        request = await openFuture.timeout(remainingTimeout());
      } catch (_) {
        unawaited(
          openFuture.then<void>(
            (pendingReq) {
              try {
                pendingReq.abort();
              } catch (_) {}
            },
            onError: (_) {},
          ),
        );
        rethrow;
      }

      // Never auto-follow redirects: prevents loopback bypass and token leakage.
      request.followRedirects = false;
      request.headers.set(HttpHeaders.contentTypeHeader, 'application/json; charset=utf-8');
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      final token = _config.pairingToken.trim();
      if (token.isNotEmpty) {
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
        request.headers.set('x-ictrl-token', token);
      }
      request.write(payload);

      final closeFuture = request.close();
      final HttpClientResponse response;
      try {
        response = await closeFuture.timeout(remainingTimeout());
      } catch (_) {
        unawaited(
          closeFuture.then<void>(
            (lateResponse) => lateResponse.listen((_) {}).cancel().catchError((_) {}),
            onError: (_) {},
          ),
        );
        rethrow;
      }

      if (response.statusCode >= 300 && response.statusCode < 400) {
        final location = response.headers.value(HttpHeaders.locationHeader) ?? '';
        await response.listen((_) {}).cancel().catchError((_) {});
        return IosIctrlResponse<Map<String, dynamic>>.failure(
          errorCode: 'ictrl_redirect_blocked',
          errorMessage: location.isNotEmpty
              ? 'iCTRL 返回了重定向响应（HTTP ${response.statusCode} -> $location），已按 fail-closed 原则拦截'
              : 'iCTRL 返回了重定向响应（HTTP ${response.statusCode}），已按 fail-closed 原则拦截',
          guidance: '为防止绕过回环隔离或泄漏配对令牌，客户端禁止自动跟随 HTTP 重定向，请核查 iCTRL 服务地址。',
          httpStatus: response.statusCode,
          rpcId: rpcId,
        );
      }

      final bodyText = await _readResponseBodyWithLimit(
        response,
        maxBytes: effectiveMaxBytes,
        remainingTimeout: remainingTimeout,
      );

      if (response.statusCode == HttpStatus.unauthorized ||
          response.statusCode == HttpStatus.forbidden) {
        return IosIctrlResponse<Map<String, dynamic>>.failure(
          errorCode: 'pairing_unauthorized',
          errorMessage: 'iCTRL 配对校验失败（HTTP ${response.statusCode}）',
          guidance: pairingRequiredGuidance,
          httpStatus: response.statusCode,
          rpcId: rpcId,
        );
      }

      if (response.statusCode < 200 || response.statusCode >= 300) {
        return IosIctrlResponse<Map<String, dynamic>>.failure(
          errorCode: 'http_error',
          errorMessage: 'iCTRL 返回 HTTP ${response.statusCode}',
          guidance: bodyText.isNotEmpty ? bodyText : notRunningGuidance,
          httpStatus: response.statusCode,
          rpcId: rpcId,
        );
      }

      final dynamic decoded = bodyText.trim().isEmpty ? <String, dynamic>{} : jsonDecode(bodyText);
      if (decoded is! Map) {
        return IosIctrlResponse<Map<String, dynamic>>.failure(
          errorCode: 'invalid_jsonrpc_response',
          errorMessage: 'iCTRL 响应不是合法的 JSON-RPC 2.0 对象',
          httpStatus: response.statusCode,
          rpcId: rpcId,
        );
      }
      final map = Map<String, dynamic>.from(decoded);
      if (map['error'] != null) {
        final err = map['error'];
        final errMap = err is Map ? Map<String, dynamic>.from(err) : <String, dynamic>{};
        final code = errMap['code']?.toString() ?? 'rpc_error';
        final message = errMap['message']?.toString() ?? err.toString();
        final isAuthErr = code == '-32001' ||
            code == '401' ||
            message.toLowerCase().contains('pair') ||
            message.toLowerCase().contains('unauthorized') ||
            message.toLowerCase().contains('token');
        return IosIctrlResponse<Map<String, dynamic>>.failure(
          errorCode: isAuthErr ? 'pairing_unauthorized' : 'rpc_error_$code',
          errorMessage: message,
          guidance: isAuthErr ? pairingRequiredGuidance : '',
          httpStatus: response.statusCode,
          rpcId: rpcId,
        );
      }

      final rawResult = map.containsKey('result') ? map['result'] : map;
      final resultMap = rawResult is Map
          ? Map<String, dynamic>.from(rawResult)
          : <String, dynamic>{'value': rawResult};
      return IosIctrlResponse<Map<String, dynamic>>.success(
        resultMap,
        httpStatus: response.statusCode,
        rpcId: rpcId,
      );
    } on _ResponseTooLargeException catch (e) {
      abortRequest();
      return IosIctrlResponse<Map<String, dynamic>>.failure(
        errorCode: 'response_too_large',
        errorMessage: 'iCTRL 响应体超过安全上限（${e.limitBytes} 字节），已中止读取',
        guidance: '请检查 iCTRL 返回数据是否异常过大（如未压缩截图或异常响应流）。',
        httpStatus: e.httpStatus,
        rpcId: rpcId,
      );
    } on SocketException catch (e) {
      abortRequest();
      return IosIctrlResponse<Map<String, dynamic>>.failure(
        errorCode: 'ictrl_not_running',
        errorMessage: '无法连接 iCTRL 服务：${e.message}',
        guidance: notRunningGuidance,
        rpcId: rpcId,
      );
    } on TimeoutException {
      abortRequest();
      return IosIctrlResponse<Map<String, dynamic>>.failure(
        errorCode: 'ictrl_timeout',
        errorMessage: '连接 iCTRL 服务超时（${_config.timeout.inMilliseconds}ms）',
        guidance: notRunningGuidance,
        rpcId: rpcId,
      );
    } on HttpException catch (e) {
      abortRequest();
      return IosIctrlResponse<Map<String, dynamic>>.failure(
        errorCode: 'ictrl_http_exception',
        errorMessage: 'iCTRL HTTP 通信异常：${e.message}',
        guidance: notRunningGuidance,
        rpcId: rpcId,
      );
    } on FormatException catch (e) {
      abortRequest();
      return IosIctrlResponse<Map<String, dynamic>>.failure(
        errorCode: 'invalid_json',
        errorMessage: '解析 iCTRL JSON 响应失败：${e.message}',
        rpcId: rpcId,
      );
    } catch (_) {
      abortRequest();
      rethrow;
    } finally {
      stopwatch.stop();
    }
  }

  /// Probes `health` RPC method (gracefully handles unstarted iCTRL).
  Future<IosIctrlResponse<Map<String, dynamic>>> health() {
    return callRpc('health');
  }

  /// Probes `status` RPC method and returns normalized reachability & pairing state.
  Future<IosIctrlResponse<IosIctrlStatus>> status() async {
    final res = await callRpc('status');
    if (!res.ok) {
      final needsPairing = res.errorCode == 'pairing_unauthorized';
      return IosIctrlResponse<IosIctrlStatus>.success(
        IosIctrlStatus(
          reachable: needsPairing,
          paired: false,
          needsPairing: needsPairing,
          guidance: res.guidance.isNotEmpty ? res.guidance : notRunningGuidance,
        ),
        httpStatus: res.httpStatus,
        rpcId: res.rpcId,
      );
    }
    final data = res.data ?? const <String, dynamic>{};
    final paired = data['paired'] == true ||
        data['authenticated'] == true ||
        (data['pairingRequired'] != true && _config.pairingToken.trim().isNotEmpty) ||
        data['pairingRequired'] == false;
    final needsPairing = data['needsPairing'] == true ||
        (data['pairingRequired'] == true && !paired);
    return IosIctrlResponse<IosIctrlStatus>.success(
      IosIctrlStatus(
        reachable: true,
        paired: paired,
        needsPairing: needsPairing,
        version: (data['version'] ?? data['ictrlVersion'] ?? '').toString(),
        bundleId: (data['activeBundleId'] ?? data['bundleId'] ?? '').toString(),
        raw: data,
        guidance: needsPairing ? pairingRequiredGuidance : 'iCTRL 已就绪',
      ),
      httpStatus: res.httpStatus,
      rpcId: res.rpcId,
    );
  }

  /// Fetches `skill` / capability manifest advertised by `iCTRL`.
  Future<IosIctrlResponse<Map<String, dynamic>>> skill() {
    return callRpc('skill');
  }

  /// Captures a screen frame as base64 PNG/JPEG.
  Future<IosIctrlResponse<IosIctrlScreenshot>> screenshot({
    String format = 'png',
    int? quality,
  }) async {
    final params = <String, dynamic>{
      'format': format,
      if (quality != null) 'quality': quality.clamp(20, 100),
    };
    final res = await callRpc('screenshot', params);
    if (!res.ok) {
      return IosIctrlResponse<IosIctrlScreenshot>.failure(
        errorCode: res.errorCode,
        errorMessage: res.errorMessage,
        guidance: res.guidance,
        httpStatus: res.httpStatus,
        rpcId: res.rpcId,
      );
    }
    return IosIctrlResponse<IosIctrlScreenshot>.success(
      IosIctrlScreenshot.fromJson(res.data ?? const <String, dynamic>{}),
      httpStatus: res.httpStatus,
      rpcId: res.rpcId,
    );
  }

  /// Reads the iOS accessibility UI hierarchy (`ui_tree` / `hierarchy`).
  Future<IosIctrlResponse<Map<String, dynamic>>> uiTree({
    int? maxDepth,
    String format = 'json',
    bool useHierarchyAlias = false,
  }) {
    final method = useHierarchyAlias ? 'hierarchy' : 'ui_tree';
    return callRpc(method, <String, dynamic>{
      'format': format,
      if (maxDepth != null && maxDepth > 0) 'maxDepth': maxDepth,
    });
  }

  /// Alias for [uiTree] using the `hierarchy` RPC method name.
  Future<IosIctrlResponse<Map<String, dynamic>>> hierarchy({
    int? maxDepth,
    String format = 'json',
  }) {
    return uiTree(maxDepth: maxDepth, format: format, useHierarchyAlias: true);
  }

  IosPoint _resolvePoint(
    double x,
    double y, {
    IosDeviceDisplayMetrics? metrics,
    bool normalized = false,
  }) {
    if (metrics == null) return IosPoint(x, y);
    if (normalized) {
      return IosCoordinateNormalizer.normalizedToLogical(x, y, metrics);
    }
    return IosCoordinateNormalizer.clampLogical(x, y, metrics);
  }

  Future<IosIctrlResponse<Map<String, dynamic>>?> _guardInteraction({
    required String actionType,
    String? text,
    String? elementLabel,
    String? bundleId,
  }) async {
    final initial = safetyGate.evaluateInteraction(
      actionType: actionType,
      text: text,
      elementLabel: elementLabel,
      bundleId: bundleId,
    );
    final finalDecision = await safetyGate.enforce(initial);
    if (finalDecision.isBlocked) {
      return IosIctrlResponse<Map<String, dynamic>>.failure(
        errorCode: 'safety_blocked:${finalDecision.code}',
        errorMessage: finalDecision.reason,
        guidance: '如需继续，请由用户本人手动完成或开启人工确认后重试。',
        safetyDecision: finalDecision,
      );
    }
    return null;
  }

  /// Single tap at `(x, y)` (supports normalized 0..1 coordinates when [metrics] is supplied).
  Future<IosIctrlResponse<Map<String, dynamic>>> tap(
    double x,
    double y, {
    String? elementLabel,
    String? bundleId,
    IosDeviceDisplayMetrics? metrics,
    bool normalized = false,
  }) async {
    final blocked = await _guardInteraction(
      actionType: 'tap',
      elementLabel: elementLabel,
      bundleId: bundleId,
    );
    if (blocked != null) return blocked;
    final pt = _resolvePoint(x, y, metrics: metrics, normalized: normalized);
    return callRpc('tap', <String, dynamic>{'x': pt.x, 'y': pt.y});
  }

  /// Double tap at `(x, y)`.
  Future<IosIctrlResponse<Map<String, dynamic>>> doubleTap(
    double x,
    double y, {
    String? elementLabel,
    String? bundleId,
    IosDeviceDisplayMetrics? metrics,
    bool normalized = false,
  }) async {
    final blocked = await _guardInteraction(
      actionType: 'double_tap',
      elementLabel: elementLabel,
      bundleId: bundleId,
    );
    if (blocked != null) return blocked;
    final pt = _resolvePoint(x, y, metrics: metrics, normalized: normalized);
    return callRpc('double_tap', <String, dynamic>{'x': pt.x, 'y': pt.y});
  }

  /// Long press at `(x, y)` for [durationMs].
  Future<IosIctrlResponse<Map<String, dynamic>>> longPress(
    double x,
    double y, {
    int durationMs = 700,
    String? elementLabel,
    String? bundleId,
    IosDeviceDisplayMetrics? metrics,
    bool normalized = false,
  }) async {
    final blocked = await _guardInteraction(
      actionType: 'long_press',
      elementLabel: elementLabel,
      bundleId: bundleId,
    );
    if (blocked != null) return blocked;
    final pt = _resolvePoint(x, y, metrics: metrics, normalized: normalized);
    return callRpc('long_press', <String, dynamic>{
      'x': pt.x,
      'y': pt.y,
      'durationMs': durationMs.clamp(200, 5000),
    });
  }

  /// Swipe from `(x1, y1)` to `(x2, y2)` over [durationMs].
  Future<IosIctrlResponse<Map<String, dynamic>>> swipe(
    double x1,
    double y1,
    double x2,
    double y2, {
    int durationMs = 300,
    String? bundleId,
    IosDeviceDisplayMetrics? metrics,
    bool normalized = false,
  }) async {
    final blocked = await _guardInteraction(
      actionType: 'swipe',
      bundleId: bundleId,
    );
    if (blocked != null) return blocked;
    final start = _resolvePoint(x1, y1, metrics: metrics, normalized: normalized);
    final end = _resolvePoint(x2, y2, metrics: metrics, normalized: normalized);
    return callRpc('swipe', <String, dynamic>{
      'x1': start.x,
      'y1': start.y,
      'x2': end.x,
      'y2': end.y,
      'durationMs': durationMs.clamp(80, 3000),
    });
  }

  /// Types [text] into the focused element, guarded by [safetyGate].
  Future<IosIctrlResponse<Map<String, dynamic>>> typeText(
    String text, {
    String? elementLabel,
    String? bundleId,
    bool submit = false,
  }) async {
    final blocked = await _guardInteraction(
      actionType: 'type_text',
      text: text,
      elementLabel: elementLabel,
      bundleId: bundleId,
    );
    if (blocked != null) return blocked;
    return callRpc('type_text', <String, dynamic>{
      'text': text,
      'submit': submit,
    });
  }

  /// Presses a hardware/system button (`home`, `volume_up`, `volume_down`, `lock`, `siri`).
  Future<IosIctrlResponse<Map<String, dynamic>>> pressButton(
    IosHardwareButton button,
  ) {
    return callRpc('press_button', <String, dynamic>{
      'button': button.wireName,
    });
  }

  /// Launches an iOS app by Bundle ID, guarded by [safetyGate].
  Future<IosIctrlResponse<Map<String, dynamic>>> launchApp(String bundleId) async {
    final initial = safetyGate.evaluateBundleId(bundleId, actionType: 'launch_app');
    final finalDecision = await safetyGate.enforce(initial);
    if (finalDecision.isBlocked) {
      return IosIctrlResponse<Map<String, dynamic>>.failure(
        errorCode: 'safety_blocked:${finalDecision.code}',
        errorMessage: finalDecision.reason,
        guidance: '安全护栏已阻止启动该应用。',
        safetyDecision: finalDecision,
      );
    }
    return callRpc('launch_app', <String, dynamic>{
      'bundleId': bundleId.trim(),
    });
  }

  /// Opens a URL / Deep Link through `iCTRL`, guarded by [safetyGate].
  Future<IosIctrlResponse<Map<String, dynamic>>> openUrl(String url) async {
    final initial = safetyGate.evaluateUrl(url, actionType: 'open_url');
    final finalDecision = await safetyGate.enforce(initial);
    if (finalDecision.isBlocked) {
      return IosIctrlResponse<Map<String, dynamic>>.failure(
        errorCode: 'safety_blocked:${finalDecision.code}',
        errorMessage: finalDecision.reason,
        guidance: '安全护栏已拦截该链接协议或高风险目标。',
        safetyDecision: finalDecision,
      );
    }
    return callRpc('open_url', <String, dynamic>{'url': url.trim()});
  }

  /// Runs an iOS Shortcut via `shortcuts://run-shortcut` through `iCTRL` `open_url`.
  Future<IosIctrlResponse<Map<String, dynamic>>> runShortcut({
    required String name,
    String? inputText,
  }) async {
    final Uri uri;
    try {
      uri = IosShortcutUrlBuilder.build(name: name, inputText: inputText);
    } on ArgumentError catch (e) {
      return IosIctrlResponse<Map<String, dynamic>>.failure(
        errorCode: 'invalid_shortcut_params',
        errorMessage: e.message?.toString() ?? e.toString(),
      );
    }
    final blocked = await _guardInteraction(
      actionType: 'run_shortcut',
      elementLabel: name,
      text: inputText,
    );
    if (blocked != null) return blocked;
    return openUrl(uri.toString());
  }
}

class _ResponseTooLargeException implements Exception {
  const _ResponseTooLargeException({
    required this.limitBytes,
    required this.observedBytes,
    required this.httpStatus,
  });

  final int limitBytes;
  final int observedBytes;
  final int httpStatus;
}
