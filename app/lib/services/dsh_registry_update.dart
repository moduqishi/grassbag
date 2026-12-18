import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../kernel/agent_kernel_port.dart';
import '../kernel/kernel_models.dart';
import '../state/app_state.dart' show kDefaultAgentKernel;
import '../state/domain_models.dart';
import 'app_update_transport.dart';

typedef DshTagFetch = Future<AppUpdateHttpResponse> Function(Uri uri, Duration timeout);

/// Public registry metadata only. It never chooses a package outside npm's
/// default channel (plus the next tag for installations already on previews).
///
/// Decoupled from concrete kernel literals via [AgentKernelPort] /
/// [KernelRuntimeDescriptor], and races primary/mirror registries concurrently
/// (with fastest-source memory) so blocked networks never stall for a full
/// primary timeout before trying the mirror.
class DshRegistryUpdate {
  const DshRegistryUpdate({
    this.fetch = _boundedFetch,
    this.budget = const Duration(milliseconds: 3500),
    this.hedgeDelay = const Duration(milliseconds: 200),
    this.kernel,
    this.descriptor,
    this.packageName,
    this.displayName,
    this.rememberFastestSource = true,
  });

  final DshTagFetch fetch;
  final Duration budget;

  /// Delay before hedging the backup registry concurrently while the preferred
  /// source is still in flight. Set to [Duration.zero] to launch all sources
  /// simultaneously. Automatically clamped to `budget ~/ 3` for tight budgets.
  final Duration hedgeDelay;

  /// Optional kernel port supplying default package/display metadata.
  final AgentKernelPort? kernel;

  /// Optional runtime descriptor overriding [kernel]'s descriptor.
  final KernelRuntimeDescriptor? descriptor;

  /// Optional explicit npm package name override (e.g. `@scope/pkg`).
  final String? packageName;

  /// Optional explicit user-facing kernel short name override.
  final String? displayName;

  /// Whether to memorize the fastest succeeding source per package name.
  final bool rememberFastestSource;

  static const List<(String, String)> _registryOrigins = [
    ('官方 npm', 'https://registry.npmjs.org'),
    ('备用来源', 'https://registry.npmmirror.com'),
  ];

  static final Map<String, int> _preferredSourceIndexByPackage = <String, int>{};

  @visibleForTesting
  static void resetPreferredSourceCache() {
    _preferredSourceIndexByPackage.clear();
  }

  @visibleForTesting
  static String? preferredSourceHostFor(String packageName) {
    final idx = _preferredSourceIndexByPackage[packageName.trim()];
    if (idx == null || idx < 0 || idx >= _registryOrigins.length) return null;
    return Uri.parse(_registryOrigins[idx].$2).host;
  }

  static Future<AppUpdateHttpResponse> _boundedFetch(Uri uri, Duration timeout) =>
      fetchAppUpdateJson(uri, timeout: timeout, maxBytes: 65536);

  KernelRuntimeDescriptor _resolveDescriptor() =>
      descriptor ?? kernel?.descriptor ?? kDefaultAgentKernel.descriptor;

  String _resolvePackageName(KernelRuntimeDescriptor desc) {
    final explicit = packageName?.trim() ?? '';
    if (explicit.isNotEmpty) return explicit;
    return desc.effectivePackageName;
  }

  String _resolveDisplayName(KernelRuntimeDescriptor desc) {
    final explicit = displayName?.trim() ?? '';
    if (explicit.isNotEmpty) return explicit;
    return desc.effectiveShortName;
  }

  Duration _effectiveHedgeDelay() {
    if (hedgeDelay <= Duration.zero || budget <= Duration.zero) {
      return Duration.zero;
    }
    final maxHedgeUs = budget.inMicroseconds ~/ 3;
    if (hedgeDelay.inMicroseconds > maxHedgeUs) {
      return Duration(microseconds: maxHedgeUs);
    }
    return hedgeDelay;
  }

  Future<DshUpdateCheckResult> check(String actual) async {
    final desc = _resolveDescriptor();
    final resolvedDisplayName = _resolveDisplayName(desc);
    final resolvedPackageName = _resolvePackageName(desc);
    final current = _DshRegistryVersion.parse(actual);
    final checkedAt = DateTime.now().millisecondsSinceEpoch;
    DshUpdateCheckResult failed(String message) => DshUpdateCheckResult(
      currentVersion: current?.text ?? '',
      latestVersion: '',
      recommendedVersion: '',
      hasUpdate: false,
      checkedAt: checkedAt,
      error: message,
    );
    if (current == null) return failed('尚未识别当前 $resolvedDisplayName 核心版本');
    if (resolvedPackageName.isEmpty) {
      return failed('当前 $resolvedDisplayName 核心未声明公开包名，无法核对更新');
    }

    final encodedPkg = Uri.encodeComponent(resolvedPackageName);
    final sources = [
      for (final (label, origin) in _registryOrigins)
        (label, Uri.parse('$origin/-/package/$encodedPkg/dist-tags')),
    ];

    final cachedIdx = rememberFastestSource
        ? (_preferredSourceIndexByPackage[resolvedPackageName] ?? 0)
        : 0;
    final preferredIdx =
        (cachedIdx >= 0 && cachedIdx < sources.length) ? cachedIdx : 0;
    final launchOrder = <int>[
      preferredIdx,
      for (var i = 0; i < sources.length; i++)
        if (i != preferredIdx) i,
    ];

    final failures = List<String?>.filled(sources.length, null);
    final settled = List<bool>.filled(sources.length, false);
    final launched = List<bool>.filled(sources.length, false);
    final timers = List<Timer?>.filled(sources.length, null);
    Timer? hedgeTimer;
    final completer = Completer<DshUpdateCheckResult>();
    var finishedCount = 0;

    void cancelAllTimers() {
      hedgeTimer?.cancel();
      hedgeTimer = null;
      for (var i = 0; i < timers.length; i++) {
        timers[i]?.cancel();
        timers[i] = null;
      }
    }

    void finishWithSuccess(int sourceIdx, DshUpdateCheckResult result) {
      if (completer.isCompleted) return;
      cancelAllTimers();
      if (rememberFastestSource) {
        _preferredSourceIndexByPackage[resolvedPackageName] = sourceIdx;
      }
      completer.complete(result);
    }

    late void Function(int sourceIdx) launchSource;

    void launchRemaining() {
      if (completer.isCompleted) return;
      hedgeTimer?.cancel();
      hedgeTimer = null;
      for (final idx in launchOrder) {
        if (!launched[idx]) {
          launchSource(idx);
        }
      }
    }

    void recordFailure(int sourceIdx, String reason) {
      if (settled[sourceIdx] || completer.isCompleted) return;
      settled[sourceIdx] = true;
      timers[sourceIdx]?.cancel();
      timers[sourceIdx] = null;
      failures[sourceIdx] = '${sources[sourceIdx].$1}：$reason';
      finishedCount += 1;
      if (finishedCount >= sources.length) {
        cancelAllTimers();
        final orderedFailures = <String>[
          for (var i = 0; i < sources.length; i++)
            if (failures[i] != null) failures[i]!,
        ];
        completer.complete(
          failed('无法核对 $resolvedDisplayName 更新（${orderedFailures.join('；')}）'),
        );
        return;
      }
      launchRemaining();
    }

    launchSource = (int sourceIdx) {
      if (launched[sourceIdx] || completer.isCompleted) return;
      launched[sourceIdx] = true;
      final (_, uri) = sources[sourceIdx];

      timers[sourceIdx] = Timer(budget, () {
        recordFailure(sourceIdx, '超时');
      });

      Future<AppUpdateHttpResponse>.sync(() => fetch(uri, budget)).then(
        (response) {
          if (settled[sourceIdx] || completer.isCompleted) return;
          final parsed = _parseResponse(
            response: response,
            current: current,
            checkedAt: checkedAt,
          );
          if (parsed.result != null) {
            finishWithSuccess(sourceIdx, parsed.result!);
          } else {
            recordFailure(sourceIdx, parsed.errorReason!);
          }
        },
        onError: (Object error, StackTrace _) {
          if (settled[sourceIdx] || completer.isCompleted) return;
          if (error is TimeoutException) {
            recordFailure(sourceIdx, '超时');
          } else if (error is FormatException) {
            recordFailure(sourceIdx, '响应不是有效的版本数据');
          } else {
            recordFailure(sourceIdx, '连接失败');
          }
        },
      );
    };

    final effectiveHedge = _effectiveHedgeDelay();
    if (effectiveHedge == Duration.zero) {
      for (final idx in launchOrder) {
        launchSource(idx);
      }
    } else {
      launchSource(launchOrder.first);
      if (sources.length > 1) {
        hedgeTimer = Timer(effectiveHedge, launchRemaining);
      }
    }

    return completer.future;
  }

  ({DshUpdateCheckResult? result, String? errorReason}) _parseResponse({
    required AppUpdateHttpResponse response,
    required _DshRegistryVersion current,
    required int checkedAt,
  }) {
    if (response.statusCode != 200) {
      return (result: null, errorReason: 'HTTP ${response.statusCode}');
    }
    if (response.body.length > 65536) {
      return (result: null, errorReason: '响应过大');
    }
    try {
      final raw = jsonDecode(response.body);
      final tags = raw is Map && raw['dist-tags'] is Map ? raw['dist-tags'] : raw;
      final latest = _DshRegistryVersion.parse(tags is Map ? tags['latest'] : null);
      if (latest == null) {
        return (result: null, errorReason: '缺少有效版本标签');
      }
      final next = _DshRegistryVersion.parse(tags is Map ? tags['next'] : null);
      var recommended = latest.compareTo(current) > 0 ? latest : current;
      if (current.pre.isNotEmpty && next != null && next.compareTo(recommended) > 0) {
        recommended = next;
      }
      return (
        result: DshUpdateCheckResult(
          currentVersion: current.text,
          latestVersion: latest.text,
          recommendedVersion: recommended.text,
          nextVersion: next?.text,
          hasUpdate: recommended.compareTo(current) > 0,
          checkedAt: checkedAt,
        ),
        errorReason: null,
      );
    } on FormatException {
      return (result: null, errorReason: '响应不是有效的版本数据');
    } catch (_) {
      return (result: null, errorReason: '连接失败');
    }
  }
}

class _DshRegistryVersion implements Comparable<_DshRegistryVersion> {
  const _DshRegistryVersion(this.text, this.base, this.pre);
  final String text;
  final List<int> base;
  final List<String> pre;

  static final _semVer = RegExp(
    r'^(0|[1-9]\d{0,8})\.(0|[1-9]\d{0,8})\.(0|[1-9]\d{0,8})(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$',
  );
  static final _numeric = RegExp(r'^\d+$');
  static final _leadingZero = RegExp(r'^0\d+$');

  static _DshRegistryVersion? parse(Object? v) {
    if (v is! String || v.length > 96) return null;
    final text = v.trim().replaceFirst(RegExp('^v'), '');
    final match = _semVer.firstMatch(text);
    if (match == null) return null;
    final pre = match[4]?.split('.') ?? const <String>[];
    if (pre.any(_leadingZero.hasMatch)) return null;
    return _DshRegistryVersion(text, [for (var i = 1; i <= 3; i++) int.parse(match[i]!)], pre);
  }

  @override
  int compareTo(_DshRegistryVersion other) {
    for (var i = 0; i < 3; i++) {
      final result = base[i].compareTo(other.base[i]);
      if (result != 0) return result;
    }
    if (pre.isEmpty) return other.pre.isEmpty ? 0 : 1;
    if (other.pre.isEmpty) return -1;
    for (var i = 0; i < pre.length && i < other.pre.length; i++) {
      final a = pre[i], b = other.pre[i];
      if (a == b) continue;
      final an = _numeric.hasMatch(a), bn = _numeric.hasMatch(b);
      if (an && bn) {
        return a.length != b.length ? a.length.compareTo(b.length) : a.compareTo(b);
      }
      if (an != bn) return an ? -1 : 1;
      return a.compareTo(b);
    }
    return pre.length.compareTo(other.pre.length);
  }
}
