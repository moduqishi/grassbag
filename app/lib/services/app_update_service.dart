import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'app_update_transport.dart';

export 'app_update_transport.dart'
    show
        AppUpdateDownloadCancelledException,
        AppUpdateMirrorProbeResult,
        AppUpdateSlowRouteException;

/// Default GitHub repository slug for in-app update checks.
/// Overridable at compile time via `--dart-define=GRASSBAG_GITHUB_REPO=owner/repo`.
const String kGrassBagGitHubRepo = String.fromEnvironment(
  'GRASSBAG_GITHUB_REPO',
  defaultValue: 'moduqishi/grassbag',
);

/// Release channel embedded at build time (`stable` or `beta`).
const String kGrassBagBuildChannel = String.fromEnvironment(
  'BUILD_CHANNEL',
  defaultValue: 'stable',
);

/// Compile-time fallback version for Web/non-Android hosts where Android PackageInfo is absent.
const String kGrassBagFallbackVersion = String.fromEnvironment(
  'GRASSBAG_VERSION_NAME',
  defaultValue: '0.1.0',
);

const int kGrassBagFallbackBuildNumber = int.fromEnvironment(
  'GRASSBAG_BUILD_NUMBER',
  defaultValue: 1,
);

/// Automatic background startup check cooldown (6 hours).
const Duration kAppUpdateAutoCheckCooldown = Duration(hours: 6);

String get kGrassBagRepoWebUrl => 'https://github.com/$kGrassBagGitHubRepo';
String get kGrassBagReleasesWebUrl => 'https://github.com/$kGrassBagGitHubRepo/releases';

@immutable
class ParsedAppVersion {
  const ParsedAppVersion({
    required this.major,
    required this.minor,
    required this.patch,
    this.buildNumber,
    this.prerelease,
  });

  final int major;
  final int minor;
  final int patch;
  final int? buildNumber;
  final String? prerelease;

  String get coreString => '$major.$minor.$patch';
  String get versionString =>
      (prerelease != null && prerelease!.isNotEmpty) ? '$coreString-$prerelease' : coreString;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is ParsedAppVersion &&
        other.major == major &&
        other.minor == minor &&
        other.patch == patch &&
        other.buildNumber == buildNumber &&
        other.prerelease == prerelease;
  }

  @override
  int get hashCode => Object.hash(major, minor, patch, buildNumber, prerelease);
}

final RegExp _kSemVerRegex = RegExp(
  r'^(beta-)?v?(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?(?:\+(\d+)|\s*\((\d+)\))?$',
  caseSensitive: false,
);

/// Parses `v0.1.2`, `0.1.2+5`, `0.1.2(5)`, `0.1.2-rc.1+3`, or `beta-v0.1.2+5` cleanly.
ParsedAppVersion? parseAppVersion(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final match = _kSemVerRegex.firstMatch(trimmed);
  if (match == null) return null;
  final hasBetaPrefix = (match.group(1)?.isNotEmpty ?? false);
  final major = int.tryParse(match.group(2) ?? '');
  final minor = int.tryParse(match.group(3) ?? '');
  final patch = int.tryParse(match.group(4) ?? '');
  if (major == null || minor == null || patch == null) return null;
  final rawPre = match.group(5)?.trim();
  final prerelease = (rawPre != null && rawPre.isNotEmpty)
      ? rawPre
      : (hasBetaPrefix ? 'beta' : null);
  final buildStr = match.group(6) ?? match.group(7);
  final buildNumber = buildStr == null ? null : int.tryParse(buildStr);
  return ParsedAppVersion(
    major: major,
    minor: minor,
    patch: patch,
    buildNumber: buildNumber,
    prerelease: prerelease,
  );
}

/// Compares two semantic versions: returns > 0 if [a] > [b], < 0 if [a] < [b], 0 if equal.
int compareAppVersions(ParsedAppVersion a, ParsedAppVersion b) {
  if (a.major != b.major) return a.major.compareTo(b.major);
  if (a.minor != b.minor) return a.minor.compareTo(b.minor);
  if (a.patch != b.patch) return a.patch.compareTo(b.patch);

  // Stable releases outrank prereleases of the exact same X.Y.Z.
  final aPre = a.prerelease;
  final bPre = b.prerelease;
  if (aPre == null && bPre != null) return 1;
  if (aPre != null && bPre == null) return -1;
  if (aPre != null && bPre != null && aPre != bPre) {
    final cmp = _compareSemVerPrerelease(aPre, bPre);
    if (cmp != 0) return cmp;
  }

  // If both expose positive build numbers, use monotonic Android versionCode as tie-breaker.
  final aBuild = a.buildNumber;
  final bBuild = b.buildNumber;
  if (aBuild != null && bBuild != null && aBuild > 0 && bBuild > 0) {
    return aBuild.compareTo(bBuild);
  }
  return 0;
}

/// SemVer 2.0 §11 dot-separated prerelease comparison (`rc.10 > rc.2`, numeric < alphanumeric).
int _compareSemVerPrerelease(String a, String b) {
  final aParts = a.split('.');
  final bParts = b.split('.');
  final minLen = aParts.length < bParts.length ? aParts.length : bParts.length;
  for (var i = 0; i < minLen; i++) {
    final ap = aParts[i];
    final bp = bParts[i];
    if (ap == bp) continue;
    final ai = int.tryParse(ap);
    final bi = int.tryParse(bp);
    if (ai != null && bi != null) {
      return ai.compareTo(bi);
    }
    if (ai != null) return -1;
    if (bi != null) return 1;
    return ap.compareTo(bp);
  }
  return aParts.length.compareTo(bParts.length);
}

@immutable
class LocalBridgeReleaseCheck {
  const LocalBridgeReleaseCheck(this.message, {this.app, this.error = false, this.sameBuild = false});
  final String message;
  final AppReleaseInfo? app;
  final bool error;
  final bool sameBuild;
}

@immutable
class AppReleaseInfo {
  const AppReleaseInfo({
    required this.tagName,
    required this.versionName,
    this.buildNumber,
    required this.title,
    required this.body,
    required this.htmlUrl,
    this.publishedAt,
    this.isPrerelease = false,
    this.apkName,
    this.apkDownloadUrl,
    this.apkSizeBytes,
    this.checksumsDownloadUrl,
    this.apkSha256,
    this.gbridgeDownloadUrl,
    this.gbridgeVersion,
    this.gbridgeSha256,
    this.metadataSourceUri,
  });

  final String tagName;
  final String versionName;
  final int? buildNumber;
  final String title;
  final String body;
  final String htmlUrl;
  final DateTime? publishedAt;
  final bool isPrerelease;
  final String? apkName;
  final String? apkDownloadUrl;
  final int? apkSizeBytes;
  final String? checksumsDownloadUrl;
  final String? apkSha256;
  final String? gbridgeDownloadUrl;
  final String? gbridgeVersion;
  final String? gbridgeSha256;
  final Uri? metadataSourceUri;

  String get versionKey =>
      (buildNumber != null && buildNumber! > 0) ? '$versionName+$buildNumber' : versionName;

  String get versionLabel =>
      (buildNumber != null && buildNumber! > 0) ? '$versionName ($buildNumber)' : versionName;

  String get formattedApkSize {
    final bytes = apkSizeBytes;
    if (bytes == null || bytes <= 0) return '';
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / 1024).toStringAsFixed(0)} KB';
  }

  static final RegExp _kApkBuildRegex =
      RegExp(r'v?\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?(?:\+|[-_.]b)(\d+)', caseSensitive: false);
  static final RegExp _kBodyBuildRegex = RegExp(r'\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?\s*\((\d+)\)');

  static final RegExp _kRuntimeAssetTagRegex = RegExp(
    r'^(?:(?:ios|android|macos)-)?runtime[-/]',
    caseSensitive: false,
  );

  static bool isRuntimeAssetTag(String tag) {
    return _kRuntimeAssetTagRegex.hasMatch(tag.trim());
  }

  static bool _isStandaloneAssetTag(String tag) {
    final lower = tag.trim().toLowerCase();
    return isRuntimeAssetTag(lower) ||
        lower.startsWith('gbridge-') ||
        lower.startsWith('gbridge/') ||
        lower.startsWith('dsh-gbridge-') ||
        lower.startsWith('dsh-gbridge/');
  }

  static AppReleaseInfo? fromGitHubReleaseJson(
    Map<String, dynamic> json, {
    Uri? metadataSourceUri,
  }) {
    final tag = json['tag_name']?.toString().trim() ?? '';
    if (tag.isEmpty || _isStandaloneAssetTag(tag)) return null;

    final parsedTag = parseAppVersion(tag);
    final versionName = parsedTag?.versionString ?? tag.replaceFirst(RegExp(r'^v'), '');
    final title = (json['name']?.toString().trim().isNotEmpty == true)
        ? json['name'].toString().trim()
        : tag;
    final body = json['body']?.toString().trim() ?? '';
    final rawHtmlUrl = json['html_url']?.toString().trim() ?? '';
    final htmlUrl = rawHtmlUrl.isNotEmpty ? rawHtmlUrl : kGrassBagReleasesWebUrl;
    final publishedRaw = json['published_at']?.toString().trim();
    final publishedAt = publishedRaw == null ? null : DateTime.tryParse(publishedRaw);
    final isPrerelease = json['prerelease'] == true;

    String? apkName;
    String? apkDownloadUrl;
    int? apkSizeBytes;
    String? checksumsDownloadUrl;
    String? gbridgeDownloadUrl;

    final assets = json['assets'];
    if (assets is List) {
      Map<String, dynamic>? preferred;
      Map<String, dynamic>? fallback;
      for (final item in assets) {
        if (item is! Map) continue;
        final map = Map<String, dynamic>.from(item);
        final name = map['name']?.toString() ?? '';
        final lower = name.toLowerCase();
        if (lower == 'dsh-gbridge.tgz') {
          final rawGbUrl = map['browser_download_url']?.toString().trim() ?? '';
          if (rawGbUrl.isNotEmpty) gbridgeDownloadUrl = rawGbUrl;
          continue;
        }
        if (lower == 'sha256sums.txt' || lower == 'sha256sums') {
          final rawSumUrl = map['browser_download_url']?.toString().trim() ?? '';
          if (rawSumUrl.isNotEmpty) {
            checksumsDownloadUrl = rawSumUrl;
          }
          continue;
        }
        if (!lower.endsWith('.apk')) continue;
        final assetState = map['state']?.toString().toLowerCase();
        if (assetState != null && assetState != 'uploaded') continue;
        if (map['browser_download_url']?.toString().trim().isNotEmpty != true) continue;
        fallback ??= map;
        if (lower.contains('arm64') || lower.contains('grassbag')) {
          preferred = map;
          if (lower.contains('arm64')) break;
        }
      }
      final chosen = preferred ?? fallback;
      if (chosen != null) {
        final rawApkName = chosen['name']?.toString().trim() ?? '';
        final rawApkUrl = chosen['browser_download_url']?.toString().trim() ?? '';
        apkName = rawApkName.isNotEmpty ? rawApkName : null;
        apkDownloadUrl = rawApkUrl.isNotEmpty ? rawApkUrl : null;
        apkSizeBytes = (chosen['size'] as num?)?.toInt();
      }
      // Continue scanning assets in case SHA256SUMS.txt or dsh-gbridge.tgz appeared after the preferred arm64 APK.
      if (checksumsDownloadUrl == null || gbridgeDownloadUrl == null) {
        for (final item in assets) {
          if (item is! Map) continue;
          final name = item['name']?.toString().trim().toLowerCase() ?? '';
          if (checksumsDownloadUrl == null && (name == 'sha256sums.txt' || name == 'sha256sums')) {
            final rawSumUrl = item['browser_download_url']?.toString().trim() ?? '';
            if (rawSumUrl.isNotEmpty) {
              checksumsDownloadUrl = rawSumUrl;
            }
          } else if (gbridgeDownloadUrl == null && name == 'dsh-gbridge.tgz') {
            final rawGbUrl = item['browser_download_url']?.toString().trim() ?? '';
            if (rawGbUrl.isNotEmpty) {
              gbridgeDownloadUrl = rawGbUrl;
            }
          }
        }
      }
    }

    final apkSha256 = extractApkSha256FromReleaseBody(body, apkName: apkName);
    String? gbridgeVersion;
    String? gbridgeSha256;
    final pcMarker = RegExp(r'<!--\s*grassbag-pc-gbridge-v1\s+([^>]+?)-->', caseSensitive: false)
        .firstMatch(body);
    if (pcMarker != null) {
      final attrs = pcMarker.group(1) ?? '';
      gbridgeVersion = RegExp(r'\bversion=([0-9A-Za-z._+-]+)').firstMatch(attrs)?.group(1);
      gbridgeSha256 = RegExp(r'\bsha256=([a-fA-F0-9]{64})').firstMatch(attrs)?.group(1)?.toLowerCase();
    } else {
      final androidMarker =
          RegExp(r'<!--\s*grassbag-android-bridge-v1\s+([^>]+?)-->', caseSensitive: false)
              .firstMatch(body);
      if (androidMarker != null) {
        gbridgeVersion = RegExp(r'\bversion=([0-9A-Za-z._+-]+)')
            .firstMatch(androidMarker.group(1) ?? '')
            ?.group(1);
      }
    }

    var buildNumber = parsedTag?.buildNumber;
    if (buildNumber == null && apkName != null) {
      final m = _kApkBuildRegex.firstMatch(apkName);
      if (m != null) buildNumber = int.tryParse(m.group(1) ?? '');
    }
    if (buildNumber == null && body.isNotEmpty) {
      final m = _kBodyBuildRegex.firstMatch(body);
      if (m != null) buildNumber = int.tryParse(m.group(1) ?? '');
    }

    return AppReleaseInfo(
      tagName: tag,
      versionName: versionName,
      buildNumber: buildNumber,
      title: title,
      body: body,
      htmlUrl: htmlUrl,
      publishedAt: publishedAt,
      isPrerelease: isPrerelease,
      apkName: apkName,
      apkDownloadUrl: apkDownloadUrl,
      apkSizeBytes: apkSizeBytes,
      checksumsDownloadUrl: checksumsDownloadUrl,
      apkSha256: apkSha256,
      gbridgeDownloadUrl: gbridgeDownloadUrl,
      gbridgeVersion: gbridgeVersion,
      gbridgeSha256: gbridgeSha256,
      metadataSourceUri: metadataSourceUri,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is AppReleaseInfo &&
        other.tagName == tagName &&
        other.versionName == versionName &&
        other.buildNumber == buildNumber &&
        other.apkDownloadUrl == apkDownloadUrl &&
        other.apkSizeBytes == apkSizeBytes &&
        other.checksumsDownloadUrl == checksumsDownloadUrl &&
        other.apkSha256 == apkSha256 &&
        other.body == body;
  }

  @override
  int get hashCode => Object.hash(
        tagName,
        versionName,
        buildNumber,
        apkDownloadUrl,
        apkSizeBytes,
        checksumsDownloadUrl,
        apkSha256,
        body,
      );
}

final RegExp _kSha256HexRegex = RegExp(r'^[0-9a-fA-F]{64}$');

/// Parses a standard `sha256sum` manifest (`<64-hex>  <filename>`) for [assetName].
String? parseSha256SumsForAsset(String content, String? assetName) {
  final target = assetName?.trim() ?? '';
  String? singleApkFallback;
  var apkEntryCount = 0;
  for (final rawLine in content.split(RegExp(r'\r?\n'))) {
    final line = rawLine.trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    final match = RegExp(r'^([0-9a-fA-F]{64})\s+\*?(.+)$').firstMatch(line);
    if (match == null) continue;
    final digest = match.group(1)!.toLowerCase();
    final rawFile = match.group(2)!.trim();
    final baseName = rawFile.split(RegExp(r'[/\\]')).last;
    if (target.isNotEmpty && (rawFile == target || baseName == target)) {
      return digest;
    }
    if (baseName.toLowerCase().endsWith('.apk')) {
      apkEntryCount++;
      singleApkFallback = digest;
    }
  }
  if (target.isEmpty && apkEntryCount == 1) {
    return singleApkFallback;
  }
  return null;
}

/// Extracts an optional 64-hex APK SHA-256 embedded in release notes as a secondary cross-check.
String? extractApkSha256FromReleaseBody(String body, {String? apkName}) {
  if (body.isEmpty) return null;
  final fromSums = parseSha256SumsForAsset(body, apkName);
  if (fromSums != null) return fromSums;
  final target = apkName?.trim() ?? '';
  for (final rawLine in body.split(RegExp(r'\r?\n'))) {
    final lower = rawLine.toLowerCase();
    final mentionsApk = (target.isNotEmpty && rawLine.contains(target)) ||
        lower.contains('.apk') ||
        lower.contains('apk sha');
    if (!mentionsApk) continue;
    final m = RegExp(r'\b([0-9a-fA-F]{64})\b').firstMatch(rawLine);
    if (m != null) return m.group(1)!.toLowerCase();
  }
  return null;
}

bool isRemoteReleaseNewer({
  required String currentVersion,
  required int currentBuild,
  required AppReleaseInfo remote,
}) {
  final current = parseAppVersion('$currentVersion+$currentBuild') ??
      parseAppVersion(currentVersion);
  final candidate = parseAppVersion(
        remote.buildNumber != null && remote.buildNumber! > 0
            ? '${remote.versionName}+${remote.buildNumber}'
            : remote.versionName,
      ) ??
      parseAppVersion(remote.tagName);
  if (current == null || candidate == null) {
    return remote.versionName.trim() != currentVersion.trim();
  }
  return compareAppVersions(candidate, current) > 0;
}

@immutable
class AppReleaseCheckResult {
  const AppReleaseCheckResult({
    this.release,
    this.error,
    this.noReleasePublished = false,
  });

  final AppReleaseInfo? release;
  final String? error;
  final bool noReleasePublished;

  bool get ok => error == null;
}

/// Ordered China mirror prefixes tried BEFORE direct GitHub API calls when checking updates.
const List<String> kAppUpdateApiMirrorPrefixes = [
  'https://gh-proxy.com/',
];

/// Ordered China mirror prefixes tried alongside direct GitHub Releases when benchmarking / downloading APKs.
const List<String> kAppUpdateDownloadMirrorPrefixes = [
  'https://gh-proxy.com/',
  'https://gh-proxy.org/',
  'https://cdn.gh-proxy.org/',
  'https://hk.gh-proxy.org/',
  'https://edgeone.gh-proxy.org/',
];

bool _looksLikeGitHubProxyPrefix(String rawUrl) {
  final trimmed = rawUrl.trim();
  if (trimmed.isEmpty) return false;
  final uri = Uri.tryParse(trimmed);
  if (uri == null || uri.host.isEmpty) return false;
  if (_isGitHubUrl(trimmed)) return false;
  return uri.scheme == 'https';
}

bool _isGitHubHost(String host) {
  final lower = host.toLowerCase();
  return lower == 'github.com' ||
      lower == 'api.github.com' ||
      lower.endsWith('.github.com') ||
      lower.endsWith('.githubusercontent.com');
}

bool _isGitHubUrl(String rawUrl) {
  final uri = Uri.tryParse(rawUrl.trim());
  final host = uri?.host.toLowerCase() ?? '';
  return _isGitHubHost(host);
}

bool _isOfficialGitHubHttpsUri(Uri uri) {
  return uri.scheme.toLowerCase() == 'https' && _isGitHubHost(uri.host);
}

/// Normalizes a URI to its independent operator authority so subdomains of the same
/// mirror (e.g. `cdn.gh-proxy.org` and `hk.gh-proxy.org`) are not counted as distinct
/// independent trust anchors during cross-source checksum verification.
String _checksumSourceAuthority(Uri uri) {
  final host = uri.host.toLowerCase();
  if (host.isEmpty) return '';
  if (_isGitHubHost(host)) return 'github.com';
  final isIpv4 = RegExp(r'^\d{1,3}(?:\.\d{1,3}){3}$').hasMatch(host);
  if (isIpv4 || host.contains(':') || !host.contains('.')) {
    return uri.hasPort ? '$host:${uri.port}' : host;
  }
  final labels = host.split('.').where((s) => s.isNotEmpty).toList(growable: false);
  if (labels.length <= 2) return host;
  const secondLevelSuffixes = {'co', 'com', 'net', 'org', 'gov', 'edu'};
  if (labels.length >= 3 &&
      labels.last.length == 2 &&
      secondLevelSuffixes.contains(labels[labels.length - 2])) {
    return labels.sublist(labels.length - 3).join('.');
  }
  return labels.sublist(labels.length - 2).join('.');
}

String _prefixWithMirror(String mirrorPrefix, String targetUrl) {
  final cleanPrefix = mirrorPrefix.trim().replaceAll(RegExp(r'/+$'), '');
  return '$cleanPrefix/$targetUrl';
}

/// Builds prioritized candidate URIs for GitHub API release metadata checks:
/// custom proxy (if configured) → China mirrors (`gh-proxy.com`) → direct `api.github.com`.
List<Uri> buildAppUpdateApiCandidateUris(
  String rawApiUrl, {
  String? customMirrorUrl,
}) {
  final cleanTarget = rawApiUrl.trim();
  final seen = <String>{};
  final out = <Uri>[];
  void addUrl(String u) {
    final trimmed = u.trim();
    if (trimmed.isEmpty || !seen.add(trimmed)) return;
    final parsed = Uri.tryParse(trimmed);
    if (parsed != null && parsed.hasScheme && parsed.host.isNotEmpty) {
      out.add(parsed);
    }
  }

  if (_isGitHubUrl(cleanTarget)) {
    final custom = customMirrorUrl?.trim() ?? '';
    if (custom.isNotEmpty && _looksLikeGitHubProxyPrefix(custom)) {
      addUrl(_prefixWithMirror(custom, cleanTarget));
    }
    for (final prefix in kAppUpdateApiMirrorPrefixes) {
      addUrl(_prefixWithMirror(prefix, cleanTarget));
    }
  }
  addUrl(cleanTarget);
  return out;
}

/// Builds prioritized candidate URIs for APK downloads:
/// custom mirror (if configured) → `gh-proxy.com` → `gh-proxy.org` → direct GitHub Releases.
List<Uri> buildAppUpdateDownloadCandidateUris(
  String rawDownloadUrl, {
  String? customMirrorUrl,
}) {
  final cleanTarget = rawDownloadUrl.trim();
  final seen = <String>{};
  final out = <Uri>[];
  void addUrl(String u) {
    final trimmed = u.trim();
    if (trimmed.isEmpty || !seen.add(trimmed)) return;
    final parsed = Uri.tryParse(trimmed);
    if (parsed != null && parsed.hasScheme && parsed.host.isNotEmpty) {
      out.add(parsed);
    }
  }

  if (_isGitHubUrl(cleanTarget)) {
    final custom = customMirrorUrl?.trim() ?? '';
    if (custom.isNotEmpty && _looksLikeGitHubProxyPrefix(custom)) {
      addUrl(_prefixWithMirror(custom, cleanTarget));
    }
    for (final prefix in kAppUpdateDownloadMirrorPrefixes) {
      addUrl(_prefixWithMirror(prefix, cleanTarget));
    }
  }
  addUrl(cleanTarget);
  return out;
}

/// Route identity follows the configured source, never the speed-test ranking.
/// Keep the optional custom proxy last in the numbering even when tried first.
String formatAppUpdateSourceLabel(Uri uri) {
  if (_isGitHubUrl(uri.toString())) return 'GitHub 直连';
  const numbers = ['一', '二', '三', '四', '五', '六'];
  final position = kAppUpdateDownloadMirrorPrefixes.indexWhere(
    (prefix) => Uri.parse(prefix).host == uri.host,
  );
  final index = position >= 0 ? position : kAppUpdateDownloadMirrorPrefixes.length;
  return '线路${index < numbers.length ? numbers[index] : index + 1}';
}

final _appUpdateEndpoint = RegExp(
  r'https?://|(?:[a-z0-9-]+\.)+(?!txt\b|apk\b|json\b)[a-z]{2,}\b|\b(?:\d{1,3}\.){3}\d{1,3}\b',
  caseSensitive: false,
);

/// Keep raw transport errors available to diagnostics, not the updater UI.
String formatAppUpdateDisplayError(Object error) {
  final text = error.toString();
  return _appUpdateEndpoint.hasMatch(text) ? '线路不可用，请稍后重试或切换线路' : text;
}

/// Sorts mirror probe results so the fastest reachable APK route comes first.
/// Healthy routes are ranked by predicted total download time (`TTFB + payload / throughput`),
/// while failed routes stay at the end in their original fallback order.
List<AppUpdateMirrorProbeResult> rankMirrorProbeResults(
  List<AppUpdateMirrorProbeResult> results, {
  int referenceBytes = 35 * 1024 * 1024,
}) {
  final indexed = <(int idx, AppUpdateMirrorProbeResult item)>[
    for (var i = 0; i < results.length; i++) (i, results[i]),
  ];
  indexed.sort((a, b) {
    final ra = a.$2;
    final rb = b.$2;
    if (ra.ok != rb.ok) return ra.ok ? -1 : 1;
    if (ra.ok && rb.ok) {
      final estA = ra.estimatedSecondsForBytes(referenceBytes);
      final estB = rb.estimatedSecondsForBytes(referenceBytes);
      final cmp = estA.compareTo(estB);
      if (cmp != 0) return cmp;
      final latCmp = ra.latencyMs.compareTo(rb.latencyMs);
      if (latCmp != 0) return latCmp;
    }
    return a.$1.compareTo(b.$1);
  });
  return [for (final e in indexed) e.$2];
}

typedef AppUpdateFetcher = Future<AppUpdateHttpResponse> Function(
  Uri uri, {
  Duration timeout,
});

/// Builds candidate URIs for fetching trusted release checksums (`SHA256SUMS.txt`):
/// ALWAYS prioritizes direct official GitHub first before falling back to mirrors so
/// an untrusted mirror cannot spoof both the APK and its checksum manifest simultaneously.
List<Uri> buildAppUpdateTrustedChecksumCandidateUris(
  String rawChecksumUrl, {
  String? customMirrorUrl,
}) {
  final cleanTarget = rawChecksumUrl.trim();
  final seen = <String>{};
  final out = <Uri>[];
  void addUrl(String u) {
    final trimmed = u.trim();
    if (trimmed.isEmpty || !seen.add(trimmed)) return;
    final parsed = Uri.tryParse(trimmed);
    if (parsed != null && parsed.hasScheme && parsed.host.isNotEmpty) {
      out.add(parsed);
    }
  }

  addUrl(cleanTarget);
  if (_isGitHubUrl(cleanTarget)) {
    for (final prefix in kAppUpdateDownloadMirrorPrefixes) {
      addUrl(_prefixWithMirror(prefix, cleanTarget));
    }
    final custom = customMirrorUrl?.trim() ?? '';
    if (custom.isNotEmpty && _looksLikeGitHubProxyPrefix(custom)) {
      addUrl(_prefixWithMirror(custom, cleanTarget));
    }
  }
  return out;
}

typedef AppUpdateApkDownloader = Future<String> Function(
  Uri uri,
  String destinationPath, {
  void Function(int receivedBytes, int totalBytes)? onProgress,
  bool Function()? isCancelled,
  int? expectedSizeBytes,
  String? expectedSha256,
  void Function(void Function() abort)? onAbortReady,
});

typedef AppUpdateMirrorProber = Future<AppUpdateMirrorProbeResult> Function(
  Uri uri, {
  required String label,
  Duration timeout,
  int maxSampleBytes,
  Duration maxStreamDuration,
  bool Function()? isCancelled,
  void Function(void Function() abort)? onAbortReady,
});

class AppUpdateService {
  const AppUpdateService({
    this.repoSlug = kGrassBagGitHubRepo,
    AppUpdateFetcher? fetcher,
    AppUpdateApkDownloader? downloader,
    AppUpdateMirrorProber? prober,
  })  : _fetcher = fetcher ?? fetchAppUpdateJson,
        _customDownloader = downloader,
        _customProber = prober;

  final String repoSlug;
  final AppUpdateFetcher _fetcher;
  final AppUpdateApkDownloader? _customDownloader;
  final AppUpdateMirrorProber? _customProber;

  AppUpdateMirrorProber get _effectiveProber => _customProber ?? probeAppUpdateMirror;

  Future<
      ({
        AppUpdateHttpResponse? response,
        Uri? sourceUri,
        Object? error,
        bool sawNotFound,
        bool sawRateLimit,
      })> _fetchFirstValidJson(
    String rawApiUrl, {
    required Duration timeout,
    String? customMirrorUrl,
    bool expectList = false,
  }) async {
    final candidates = buildAppUpdateApiCandidateUris(
      rawApiUrl,
      customMirrorUrl: customMirrorUrl,
    );
    Object? lastError;
    AppUpdateHttpResponse? lastResponse;
    Uri? lastSourceUri;
    var officialNotFound = false;
    var allNotFound = candidates.isNotEmpty;
    var sawRateLimit = false;

    for (var i = 0; i < candidates.length; i++) {
      final candidate = candidates[i];
      final isDirectFallback = i == candidates.length - 1;
      try {
        final resp = await _fetcher(candidate, timeout: timeout);
        if (resp.statusCode == 200) {
          allNotFound = false;
          final bodyTrim = resp.body.trimLeft();
          if (bodyTrim.startsWith('{') || bodyTrim.startsWith('[')) {
            try {
              final decoded = jsonDecode(bodyTrim);
              final isValidRelease = expectList
                  ? (decoded is List &&
                      (decoded.isEmpty ||
                          decoded.any((e) => e is Map && e.containsKey('tag_name'))))
                  : (decoded is Map && decoded.containsKey('tag_name'));
              if (isValidRelease) {
                return (
                  response: resp,
                  sourceUri: candidate,
                  error: null,
                  sawNotFound: false,
                  sawRateLimit: false,
                );
              }
            } catch (_) {}
          }
          // Mirror returned HTML/text or non-release JSON error page — fail over without retaining it.
          lastError = const FormatException('镜像返回了非法的版本 JSON 内容');
          continue;
        }
        lastResponse = resp;
        lastSourceUri = candidate;
        if (resp.statusCode == 404) {
          if (isDirectFallback) {
            officialNotFound = true;
            return (
              response: resp,
              sourceUri: candidate,
              error: null,
              sawNotFound: true,
              sawRateLimit: false,
            );
          }
          continue;
        }
        allNotFound = false;
        if (resp.statusCode == 403) {
          sawRateLimit = true;
          if (isDirectFallback) {
            return (
              response: resp,
              sourceUri: candidate,
              error: null,
              sawNotFound: false,
              sawRateLimit: true,
            );
          }
          continue;
        }
      } catch (e) {
        allNotFound = false;
        lastError = e;
      }
    }

    return (
      response: lastResponse,
      sourceUri: lastSourceUri,
      error: lastError,
      sawNotFound: officialNotFound || allNotFound,
      sawRateLimit: sawRateLimit,
    );
  }

  /// Read-only official release inspection. A desktop plugin archive is
  /// not the Android overlay; no standalone bridge bytes are downloaded.
  Future<LocalBridgeReleaseCheck> checkOfficialAndroidBridge({
    required String installedArchiveSha256,
    required bool isBundledActiveSlot,
    required String currentAppVersion,
    required int currentAppBuild,
    Duration timeout = const Duration(seconds: 6),
  }) async {
    const noStandalone = '当前未提供经验证的独立连接桥更新包。';
    final cleanSlug = repoSlug.trim();
    if (!RegExp(r'^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$').hasMatch(cleanSlug)) {
      return const LocalBridgeReleaseCheck('无法识别官方更新仓库。', error: true);
    }
    final marker = RegExp(
      r'^<!-- grassbag-android-bridge-v1 apk=([a-f0-9]{64}) bridge=([a-f0-9]{64}) version=([0-9]+\.[0-9]+\.[0-9]+(?:[+-][0-9A-Za-z.+-]{1,64})?) -->$',
      multiLine: true,
    );
    try {
      final endpoint = Uri.https('api.github.com', '/repos/$cleanSlug/releases', {'per_page': '10'});
      final body = await _fetcher(endpoint, timeout: timeout).timeout(timeout);
      if (body.statusCode != 200) {
        return LocalBridgeReleaseCheck('官方发行查询失败（HTTP ${body.statusCode}）。请稍后重试。', error: true);
      }
      if (body.body.length > 1024 * 1024) {
        return const LocalBridgeReleaseCheck('官方发行数据过大，未能核对。', error: true);
      }
      final releases = jsonDecode(body.body);
      if (releases is! List) {
        return const LocalBridgeReleaseCheck('官方发行数据格式异常，未能核对。', error: true);
      }
      AppReleaseInfo? app;
      Map<String, dynamic>? selected;
      ParsedAppVersion? latest;
      for (final raw in releases.whereType<Map<String, dynamic>>()) {
        if (raw['draft'] == true || raw['prerelease'] == true) continue;
        final info = _publishedAppRelease(
          raw,
          requireApk: true,
          requireValidTag: false,
        );
        if (info == null) continue;
        final tagVersion = parseAppVersion(info.tagName);
        if (tagVersion == null) {
          return const LocalBridgeReleaseCheck(
            '无法核对官方 Android 发行版本，未提供更新。$noStandalone',
            error: true,
          );
        }
        // An App update may replace the bundled bridge; inequality alone does
        // not establish release order. Keep this stricter than the App updater.
        final build = info.buildNumber;
        final order = build == null
            ? tagVersion
            : parseAppVersion('${tagVersion.versionString}+$build') ?? tagVersion;
        if (latest == null || compareAppVersions(order, latest) > 0) {
          app = info;
          selected = raw;
          latest = order;
        }
      }
      if (app == null || selected == null || latest == null) {
        return const LocalBridgeReleaseCheck(noStandalone);
      }
      final markers = marker.allMatches(app.body).take(2).toList();
      final asset = (selected['assets'] as List?)?.whereType<Map<String, dynamic>>()
          .where((a) => a['name'] == app!.apkName).singleOrNull;
      if (markers.length != 1 || asset == null) {
        return const LocalBridgeReleaseCheck('官方 APK 未公布可核对的内置桥构建信息。$noStandalone');
      }
      final coverage = markers.single;
      final apkSha = coverage[1]!;
      final url = Uri.tryParse(asset['browser_download_url']?.toString() ?? '');
      final path = url?.pathSegments ?? const [];
      final officialPath = path.length == 6 && '${path[0]}/${path[1]}' == cleanSlug &&
          path[2] == 'releases' && path[3] == 'download' && path[4] == app.tagName && path[5] == app.apkName;
      if (asset['digest'] != 'sha256:$apkSha' || app.apkSha256 != apkSha ||
          url?.scheme != 'https' || url?.host != 'github.com' || !officialPath) {
        return const LocalBridgeReleaseCheck('官方 APK 与连接桥说明的校验记录不匹配，未提供更新。', error: true);
      }
      if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(installedArchiveSha256)) {
        return const LocalBridgeReleaseCheck('已查询官方发行，但当前槽没有历史构建校验记录，无法比较。$noStandalone');
      }
      if (installedArchiveSha256 == coverage[2]) {
        return const LocalBridgeReleaseCheck('官方 APK 随附的连接桥与已安装构建相同。$noStandalone', sameBuild: true);
      }
      if (isBundledActiveSlot) {
        final installedApp = parseAppVersion('$currentAppVersion+$currentAppBuild') ??
            parseAppVersion(currentAppVersion);
        if (installedApp == null) {
          return const LocalBridgeReleaseCheck(
            '无法核对本机 App 版本，未提供更新。$noStandalone',
            error: true,
          );
        }
        if (compareAppVersions(latest, installedApp) > 0) {
          return LocalBridgeReleaseCheck('GrassBag v${app.versionLabel} 已包含另一版内置连接桥。', app: app);
        }
      }
      return const LocalBridgeReleaseCheck('当前槽的构建与官方 APK 随附构建不同，不能替它判断升降级。$noStandalone');
    } on TimeoutException {
      return const LocalBridgeReleaseCheck('官方连接桥查询超时，请稍后重试。', error: true);
    } catch (_) {
      return const LocalBridgeReleaseCheck('无法读取官方连接桥发布信息，请检查网络后重试。', error: true);
    }
  }

  Future<AppReleaseCheckResult> fetchLatestRelease({
    Duration timeout = const Duration(seconds: 12),
    String? customMirrorUrl,
    bool requireAndroidApk = false,
  }) async {
    final cleanSlug = repoSlug.trim();
    if (cleanSlug.isEmpty || !cleanSlug.contains('/')) {
      return const AppReleaseCheckResult(error: '未配置有效的 GitHub 仓库地址');
    }

    final latestUrl = 'https://api.github.com/repos/$cleanSlug/releases/latest';
    final latestAttempt = await _fetchFirstValidJson(
      latestUrl,
      timeout: timeout,
      customMirrorUrl: customMirrorUrl,
    );
    final resp = latestAttempt.response;
    if (resp != null && resp.statusCode == 200) {
      try {
        final decoded = jsonDecode(resp.body);
        if (decoded is Map<String, dynamic>) {
          final info = _publishedAppRelease(
            decoded,
            requireApk: requireAndroidApk,
            metadataSourceUri: latestAttempt.sourceUri,
          );
          if (info != null) {
            return AppReleaseCheckResult(release: info);
          }
          // A runtime or gbridge-only release may surface through GitHub or a
          // mirror. It isn't an App update and must not mask an available APK.
          final listUrl = 'https://api.github.com/repos/$cleanSlug/releases?per_page=10';
          final listAttempt = await _fetchFirstValidJson(
            listUrl,
            timeout: timeout,
            customMirrorUrl: customMirrorUrl,
            expectList: true,
          );
          final listResp = listAttempt.response;
          if (listResp != null && listResp.statusCode == 200) {
            final listDecoded = jsonDecode(listResp.body);
            if (listDecoded is List) {
              AppReleaseInfo? newest;
              for (final item in listDecoded.whereType<Map<String, dynamic>>()) {
                final candidate = _publishedAppRelease(
                  item,
                  requireApk: requireAndroidApk,
                  metadataSourceUri: listAttempt.sourceUri,
                );
                if (candidate == null) continue;
                if (newest == null || isRemoteReleaseNewer(
                  currentVersion: newest.versionName,
                  currentBuild: newest.buildNumber ?? 0,
                  remote: candidate,
                )) {
                  newest = candidate;
                }
              }
              return newest == null
                  ? const AppReleaseCheckResult(noReleasePublished: true)
                  : AppReleaseCheckResult(release: newest);
            }
          }
        }
        return const AppReleaseCheckResult(error: '解析 GitHub Release 元数据失败');
      } catch (e) {
        return AppReleaseCheckResult(
          error: '解析更新元数据失败：${_friendlyNetworkError(e)}',
        );
      }
    }

    if (latestAttempt.sawNotFound && (resp == null || resp.statusCode == 404)) {
      return const AppReleaseCheckResult(noReleasePublished: true);
    }

    if (latestAttempt.sawRateLimit && (resp == null || resp.statusCode == 403)) {
      return const AppReleaseCheckResult(
        error: 'GitHub API 请求频率受限，请稍后再试或直接前往 Release 页面',
      );
    }

    if (resp != null && resp.statusCode != 200) {
      return AppReleaseCheckResult(
        error: '检查更新失败（GitHub HTTP ${resp.statusCode}）',
      );
    }

    return AppReleaseCheckResult(
      error: '无法连接更新源：${_friendlyNetworkError(latestAttempt.error ?? '网络异常')}',
    );
  }

  AppReleaseInfo? _publishedAppRelease(
    Map<String, dynamic> json, {
    required bool requireApk,
    bool requireValidTag = true,
    Uri? metadataSourceUri,
  }) {
    if (json['draft'] == true || json['prerelease'] == true) return null;
    final info = AppReleaseInfo.fromGitHubReleaseJson(
      json,
      metadataSourceUri: metadataSourceUri,
    );
    if (info == null) return null;
    if (requireValidTag && parseAppVersion(info.tagName) == null) return null;
    if (requireApk && info.apkDownloadUrl == null) return null;
    return info;
  }

  /// Fetches and verifies the trusted SHA-256 digest for [release]'s APK from `SHA256SUMS.txt`
  /// with cross-origin trust anchoring:
  /// 1. Direct HTTPS official GitHub (`github.com` / `githubusercontent.com`) is trusted as the primary anchor.
  /// 2. When direct GitHub is unreachable, a single untrusted/same-origin mirror (custom mirror,
  ///    metadata mirror, or non-GitHub APK host) can NEVER self-sign its own APK checksum.
  ///    Non-official checksums require corroboration from either an independent `release.apkSha256`
  ///    or at least two distinct mirror authorities (including at least one independent of the
  ///    custom mirror / metadata / non-GitHub APK host).
  Future<String?> resolveExpectedApkSha256(
    AppReleaseInfo release, {
    Duration timeout = const Duration(seconds: 12),
    String? customMirrorUrl,
  }) async {
    final bodyDigest = release.apkSha256?.trim().toLowerCase();
    final validBodyDigest =
        (bodyDigest != null && _kSha256HexRegex.hasMatch(bodyDigest)) ? bodyDigest : null;
    final sumsUrl = release.checksumsDownloadUrl?.trim() ?? '';
    if (sumsUrl.isEmpty) {
      return validBodyDigest;
    }

    final untrustedSameOrigins = <String>{};
    final customUri = customMirrorUrl != null && customMirrorUrl.trim().isNotEmpty
        ? Uri.tryParse(customMirrorUrl.trim())
        : null;
    if (customUri != null && customUri.host.isNotEmpty && !_isOfficialGitHubHttpsUri(customUri)) {
      final auth = _checksumSourceAuthority(customUri);
      if (auth.isNotEmpty) untrustedSameOrigins.add(auth);
    }

    final metadataUri = release.metadataSourceUri;
    final metadataIsNonOfficial = metadataUri != null && !_isOfficialGitHubHttpsUri(metadataUri);
    final metadataAuthority =
        metadataIsNonOfficial ? _checksumSourceAuthority(metadataUri) : null;
    if (metadataAuthority != null && metadataAuthority.isNotEmpty) {
      untrustedSameOrigins.add(metadataAuthority);
    }

    final apkUri = release.apkDownloadUrl != null && release.apkDownloadUrl!.trim().isNotEmpty
        ? Uri.tryParse(release.apkDownloadUrl!.trim())
        : null;
    if (apkUri != null && apkUri.host.isNotEmpty && !_isOfficialGitHubHttpsUri(apkUri)) {
      final auth = _checksumSourceAuthority(apkUri);
      if (auth.isNotEmpty) untrustedSameOrigins.add(auth);
    }

    final candidates = buildAppUpdateTrustedChecksumCandidateUris(
      sumsUrl,
      customMirrorUrl: customMirrorUrl,
    );
    final observedByAuthority = <String, String>{};
    Object? lastError;

    for (final candidate in candidates) {
      try {
        final resp = await _fetcher(candidate, timeout: timeout);
        if (resp.statusCode != 200) {
          lastError = StateError('SHA256SUMS HTTP ${resp.statusCode}');
          continue;
        }
        final parsed = parseSha256SumsForAsset(resp.body, release.apkName);
        if (parsed == null) {
          lastError = const FormatException('SHA256SUMS.txt 中未找到对应 APK 的 SHA-256 校验值');
          continue;
        }
        if (validBodyDigest != null && validBodyDigest != parsed) {
          throw const FormatException('发布校验清单与版本说明中的 APK SHA-256 不一致，已中止更新');
        }
        if (_isOfficialGitHubHttpsUri(candidate)) {
          return parsed;
        }

        final authority = _checksumSourceAuthority(candidate);
        for (final entry in observedByAuthority.entries) {
          if (entry.value != parsed) {
            throw const FormatException('多个校验源返回的 APK SHA-256 不一致，疑似镜像篡改，已中止更新');
          }
        }
        if (authority.isNotEmpty) {
          observedByAuthority[authority] = parsed;
        }

        final isIndependentAnchor =
            authority.isNotEmpty && !untrustedSameOrigins.contains(authority);

        // If release notes carried a SHA-256 from official/caller-supplied metadata, OR from a
        // different mirror authority than this checksum source, corroboration succeeds.
        if (validBodyDigest != null &&
            (!metadataIsNonOfficial ||
                (authority.isNotEmpty && authority != metadataAuthority))) {
          return parsed;
        }

        // Without official direct GitHub or an independent release-note digest, require
        // cross-source consensus across at least 2 distinct authorities with at least 1
        // authority independent of the custom/metadata/APK origin.
        final matchingAuthorities = observedByAuthority.entries
            .where((e) => e.value == parsed)
            .map((e) => e.key)
            .toSet();
        final hasIndependentMatch = isIndependentAnchor ||
            matchingAuthorities.any((auth) => !untrustedSameOrigins.contains(auth));
        if (matchingAuthorities.length >= 2 && hasIndependentMatch) {
          return parsed;
        }
        lastError = const FormatException('单一非官方镜像校验源无法自证可信，需要官方直连或跨源交叉校验');
      } catch (e) {
        if (e is FormatException && e.message.contains('不一致')) {
          rethrow;
        }
        lastError = e;
      }
    }
    if (validBodyDigest != null && !metadataIsNonOfficial) {
      return validBodyDigest;
    }
    throw Exception('无法获取可信 APK SHA-256 校验清单：${_friendlyNetworkError(lastError ?? '网络异常')}');
  }

  /// Benchmarks all candidate download routes (mirrors + direct GitHub) in parallel using a
  /// lightweight HTTP Range sample (`256 KB`) with APK magic verification and smart early-winner cutoff.
  Future<List<AppUpdateMirrorProbeResult>> benchmarkDownloadRoutes({
    required String downloadUrl,
    String? customMirrorUrl,
    int? expectedSizeBytes,
    Duration probeTimeout = const Duration(milliseconds: 4500),
    Duration earlyCutoffGrace = const Duration(milliseconds: 1200),
    double fastThresholdBytesPerSec = 1.2 * 1024 * 1024,
    bool Function()? isCancelled,
    void Function(void Function() abort)? onAbortReady,
  }) async {
    final candidates = buildAppUpdateDownloadCandidateUris(
      downloadUrl,
      customMirrorUrl: customMirrorUrl,
    );
    if (candidates.isEmpty) return const [];
    if (isCancelled?.call() == true) {
      throw const AppUpdateDownloadCancelledException();
    }

    final prober = _effectiveProber;
    final refBytes = (expectedSizeBytes != null && expectedSizeBytes > 0)
        ? expectedSizeBytes
        : 35 * 1024 * 1024;
    final completed = List<bool>.filled(candidates.length, false);
    final aborters = List<void Function()?>.filled(candidates.length, null);
    var userAborted = false;
    var healthyCount = 0;
    Timer? earlyCutoffTimer;
    Timer? hardCapTimer;

    void abortUnfinished({required bool byUser}) {
      if (byUser) userAborted = true;
      for (var i = 0; i < aborters.length; i++) {
        if (!completed[i]) {
          try {
            aborters[i]?.call();
          } catch (_) {}
        }
      }
    }

    onAbortReady?.call(() => abortUnfinished(byUser: true));

    hardCapTimer = Timer(
      probeTimeout + const Duration(milliseconds: 2200),
      () => abortUnfinished(byUser: false),
    );

    final futures = <Future<AppUpdateMirrorProbeResult>>[];
    for (var i = 0; i < candidates.length; i++) {
      final idx = i;
      final candidate = candidates[idx];
      final label = formatAppUpdateSourceLabel(candidate);
      futures.add(
        prober(
          candidate,
          label: label,
          timeout: probeTimeout,
          isCancelled: () => userAborted || isCancelled?.call() == true,
          onAbortReady: (abort) => aborters[idx] = abort,
        ).then((res) {
          completed[idx] = true;
          if (res.ok) {
            healthyCount++;
            final hasFastWinner = res.bytesPerSecond >= fastThresholdBytesPerSec;
            if ((hasFastWinner || healthyCount >= 3) && earlyCutoffTimer == null) {
              earlyCutoffTimer = Timer(
                earlyCutoffGrace,
                () => abortUnfinished(byUser: false),
              );
            }
          }
          return res;
        }).catchError((Object err) {
          completed[idx] = true;
          return AppUpdateMirrorProbeResult(
            uri: candidate,
            label: label,
            ok: false,
            error: _friendlyNetworkError(err),
          );
        }),
      );
    }

    try {
      final results = await Future.wait(futures);
      if (userAborted || isCancelled?.call() == true) {
        throw const AppUpdateDownloadCancelledException();
      }
      return rankMirrorProbeResults(results, referenceBytes: refBytes);
    } finally {
      earlyCutoffTimer?.cancel();
      hardCapTimer.cancel();
    }
  }

  Future<String> downloadApk({
    required String downloadUrl,
    required String destinationPath,
    void Function(int receivedBytes, int totalBytes)? onProgress,
    bool Function()? isCancelled,
    int? expectedSizeBytes,
    String? expectedSha256,
    void Function(void Function() abort)? onAbortReady,
    String? customMirrorUrl,
    void Function(String sourceLabel)? onSourceChanged,
    bool? enableSpeedTest,
    List<AppUpdateMirrorProbeResult>? preRankedResults,
    String? preferredRouteUri,
    void Function(List<AppUpdateMirrorProbeResult> results)? onBenchmarkComplete,
  }) async {
    final candidates = buildAppUpdateDownloadCandidateUris(
      downloadUrl,
      customMirrorUrl: customMirrorUrl,
    );
    if (candidates.isEmpty) {
      throw ArgumentError('无效的 APK 下载地址');
    }

    final shouldSpeedTest =
        enableSpeedTest ?? (_customProber != null || _customDownloader == null);
    final probeByUri = <String, AppUpdateMirrorProbeResult>{};
    List<Uri> orderedCandidates = candidates;

    if (candidates.length > 1) {
      List<AppUpdateMirrorProbeResult>? ranked = preRankedResults;
      final candidateKeys = {for (final c in candidates) c.toString()};
      final hasMatchingPreRanked = ranked != null &&
          ranked.isNotEmpty &&
          ranked.any((r) => candidateKeys.contains(r.uri.toString()));

      if (!hasMatchingPreRanked && shouldSpeedTest && preferredRouteUri == null) {
        if (isCancelled?.call() == true) {
          throw const AppUpdateDownloadCancelledException();
        }
        onSourceChanged?.call('正在测速优选最快线路…');
        ranked = await benchmarkDownloadRoutes(
          downloadUrl: downloadUrl,
          customMirrorUrl: customMirrorUrl,
          expectedSizeBytes: expectedSizeBytes,
          isCancelled: isCancelled,
          onAbortReady: onAbortReady,
        );
        onBenchmarkComplete?.call(ranked);
      }

      if (ranked != null && ranked.isNotEmpty) {
        for (final r in ranked) {
          probeByUri[r.uri.toString()] = r;
        }
        final seen = <String>{};
        final nextOrder = <Uri>[];
        for (final r in ranked) {
          final k = r.uri.toString();
          if (candidateKeys.contains(k) && seen.add(k)) {
            nextOrder.add(r.uri);
          }
        }
        for (final c in candidates) {
          if (seen.add(c.toString())) {
            nextOrder.add(c);
          }
        }
        orderedCandidates = nextOrder;
      }

      final cleanPreferred = preferredRouteUri?.trim() ?? '';
      if (cleanPreferred.isNotEmpty) {
        final matchIdx =
            orderedCandidates.indexWhere((u) => u.toString() == cleanPreferred);
        if (matchIdx > 0) {
          final picked = orderedCandidates[matchIdx];
          orderedCandidates = [
            picked,
            for (var i = 0; i < orderedCandidates.length; i++)
              if (i != matchIdx) orderedCandidates[i],
          ];
        }
      }
    }

    Object? lastError;
    for (var i = 0; i < orderedCandidates.length; i++) {
      final candidate = orderedCandidates[i];
      if (isCancelled?.call() == true) {
        throw const AppUpdateDownloadCancelledException();
      }
      final baseLabel = formatAppUpdateSourceLabel(candidate);
      final probe = probeByUri[candidate.toString()];
      final displayLabel = (probe != null && probe.ok)
          ? '$baseLabel（测速 ${probe.formattedSpeed}）'
          : baseLabel;
      onSourceChanged?.call(displayLabel);
      final hasMoreFallbacks = i < orderedCandidates.length - 1;
      try {
        final customDl = _customDownloader;
        if (customDl != null) {
          return await customDl(
            candidate,
            destinationPath,
            onProgress: onProgress,
            isCancelled: isCancelled,
            expectedSizeBytes: expectedSizeBytes,
            expectedSha256: expectedSha256,
            onAbortReady: onAbortReady,
          );
        }
        return await downloadAppUpdateApk(
          candidate,
          destinationPath,
          onProgress: onProgress,
          isCancelled: isCancelled,
          expectedSizeBytes: expectedSizeBytes,
          expectedSha256: expectedSha256,
          onAbortReady: onAbortReady,
          allowSlowFailover: hasMoreFallbacks,
        );
      } on AppUpdateDownloadCancelledException {
        rethrow;
      } catch (e) {
        if (isCancelled?.call() == true) {
          throw const AppUpdateDownloadCancelledException();
        }
        lastError = e;
      }
    }
    throw lastError ?? Exception('所有更新下载源均不可用，请检查网络连接后重试');
  }

  static String _friendlyNetworkError(Object error) {
    final raw = error.toString();
    if (raw.contains('TimeoutException')) return '连接超时，请检查网络或代理设置';
    if (raw.contains('SocketException') || raw.contains('Failed host lookup')) {
      return '网络不可达或 DNS 解析失败';
    }
    if (raw.contains('HandshakeException')) return 'TLS 证书校验失败';
    final display = formatAppUpdateDisplayError(error);
    if (display != raw) return display;
    return raw.length > 90 ? '${raw.substring(0, 90)}…' : raw;
  }
}
