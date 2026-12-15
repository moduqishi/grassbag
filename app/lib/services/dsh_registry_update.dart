import 'dart:async';
import 'dart:convert';

import '../state/domain_models.dart';
import 'app_update_transport.dart';

typedef DshTagFetch = Future<AppUpdateHttpResponse> Function(Uri uri, Duration timeout);

/// Public registry metadata only. It never chooses a package outside npm's
/// default channel (plus the next tag for installations already on previews).
class DshRegistryUpdate {
  const DshRegistryUpdate({this.fetch = _boundedFetch, this.budget = const Duration(milliseconds: 3500)});

  final DshTagFetch fetch;
  final Duration budget;

  static Future<AppUpdateHttpResponse> _boundedFetch(Uri uri, Duration timeout) =>
      fetchAppUpdateJson(uri, timeout: timeout, maxBytes: 65536);

  static const _sources = [
    ('官方 npm', 'https://registry.npmjs.org/-/package/%40deepseek-ai%2Fdsh/dist-tags'),
    ('备用来源', 'https://registry.npmmirror.com/-/package/%40deepseek-ai%2Fdsh/dist-tags'),
  ];

  Future<DshUpdateCheckResult> check(String actual) async {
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
    if (current == null) return failed('尚未识别当前 DSH 核心版本');
    final failures = <String>[];
    for (final (label, endpoint) in _sources) {
      try {
        final response = await fetch(Uri.parse(endpoint), budget).timeout(budget);
        if (response.statusCode != 200) {
          failures.add('$label：HTTP ${response.statusCode}');
          continue;
        }
        if (response.body.length > 65536) {
          failures.add('$label：响应过大');
          continue;
        }
        final raw = jsonDecode(response.body);
        final tags = raw is Map && raw['dist-tags'] is Map ? raw['dist-tags'] : raw;
        final latest = _DshRegistryVersion.parse(tags is Map ? tags['latest'] : null);
        if (latest == null) {
          failures.add('$label：缺少有效版本标签');
          continue;
        }
        final next = _DshRegistryVersion.parse(tags is Map ? tags['next'] : null);
        var recommended = latest.compareTo(current) > 0 ? latest : current;
        if (current.pre.isNotEmpty && next != null && next.compareTo(recommended) > 0) {
          recommended = next;
        }
        return DshUpdateCheckResult(
          currentVersion: current.text,
          latestVersion: latest.text,
          recommendedVersion: recommended.text,
          nextVersion: next?.text,
          hasUpdate: recommended.compareTo(current) > 0,
          checkedAt: checkedAt,
        );
      } on TimeoutException {
        failures.add('$label：超时');
      } on FormatException {
        failures.add('$label：响应不是有效的版本数据');
      } catch (_) {
        failures.add('$label：连接失败');
      }
    }
    return failed('无法核对 DSH 更新（${failures.join('；')}）');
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
