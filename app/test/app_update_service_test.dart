import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:grassbag/services/app_update_service.dart';
import 'package:grassbag/services/app_update_transport.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/settings/app_update_sheet.dart';

import 'support/loopback_http.dart';

void main() {
  group('SemVer & build comparison', () {
    test('parses v-prefix, build numbers, parentheses, and prereleases', () {
      expect(
        parseAppVersion('v0.1.2+5'),
        const ParsedAppVersion(major: 0, minor: 1, patch: 2, buildNumber: 5),
      );
      expect(
        parseAppVersion('0.2.0(12)'),
        const ParsedAppVersion(major: 0, minor: 2, patch: 0, buildNumber: 12),
      );
      expect(
        parseAppVersion('beta-v1.0.0-rc.1+8'),
        const ParsedAppVersion(
          major: 1,
          minor: 0,
          patch: 0,
          buildNumber: 8,
          prerelease: 'rc.1',
        ),
      );
      final betaPrefixed = parseAppVersion('beta-v0.1.2+5');
      expect(
        betaPrefixed,
        const ParsedAppVersion(
          major: 0,
          minor: 1,
          patch: 2,
          buildNumber: 5,
          prerelease: 'beta',
        ),
      );
      expect(
        compareAppVersions(parseAppVersion('v0.1.2+5')!, betaPrefixed!),
        greaterThan(0),
      );
      expect(parseAppVersion('not-a-version'), isNull);
    });

    test('compares major/minor/patch, stable vs prerelease, and monotonic buildNumber', () {
      final v010 = parseAppVersion('0.1.0+1')!;
      final v011 = parseAppVersion('0.1.1+2')!;
      final v020 = parseAppVersion('0.2.0+10')!;
      final v011Build3 = parseAppVersion('0.1.1+3')!;
      final v011Pre = parseAppVersion('0.1.1-beta.1+5')!;

      expect(compareAppVersions(v011, v010), greaterThan(0));
      expect(compareAppVersions(v020, v011), greaterThan(0));
      expect(compareAppVersions(v011Build3, v011), greaterThan(0));
      expect(compareAppVersions(v011, v011Pre), greaterThan(0));
      expect(compareAppVersions(v010, v010), 0);
    });
  });

  group('GitHub Release JSON parsing & AppUpdateService', () {
    test('selects arm64 APK asset and extracts build number from filename/body', () {
      final info = AppReleaseInfo.fromGitHubReleaseJson({
        'tag_name': 'v0.1.2',
        'name': 'v0.1.2',
        'body': '## 正式版发布\n\n- 版本：`0.1.2(3)`\n- 优化液态玻璃质感',
        'html_url': 'https://github.com/moduqishi/grassbag/releases/tag/v0.1.2',
        'published_at': '2026-11-24T10:00:00Z',
        'prerelease': false,
        'assets': [
          {
            'name': 'SHA256SUMS.txt',
            'size': 256,
            'browser_download_url': 'https://example.com/SHA256SUMS.txt',
          },
          {
            'name': 'grassbag-v0.1.2+3-arm64-v8a.apk',
            'size': 210 * 1024 * 1024,
            'browser_download_url': 'https://example.com/grassbag-v0.1.2+3-arm64-v8a.apk',
          },
        ],
      });

      expect(info, isNotNull);
      expect(info!.versionName, '0.1.2');
      expect(info.buildNumber, 3);
      expect(info.versionKey, '0.1.2+3');
      expect(info.versionLabel, '0.1.2 (3)');
      expect(info.apkName, 'grassbag-v0.1.2+3-arm64-v8a.apk');
      expect(info.formattedApkSize, '210.0 MB');
      expect(
        isRemoteReleaseNewer(currentVersion: '0.1.0', currentBuild: 1, remote: info),
        isTrue,
      );
      expect(
        isRemoteReleaseNewer(currentVersion: '0.1.2', currentBuild: 3, remote: info),
        isFalse,
      );
    });

    test('prefers China mirror first and falls back cleanly on mirror error, 404, or 403', () async {
      final seenUris = <String>[];
      final okService = AppUpdateService(
        repoSlug: 'moduqishi/grassbag',
        fetcher: (uri, {timeout = const Duration(seconds: 12)}) async {
          seenUris.add(uri.toString());
          return AppUpdateHttpResponse(
            statusCode: 200,
            body: jsonEncode({
              'tag_name': 'v0.1.5',
              'name': 'v0.1.5',
              'body': '- 修复若干细节',
              'html_url': 'https://github.com/moduqishi/grassbag/releases/tag/v0.1.5',
              'assets': [
                {
                  'name': 'grassbag-v0.1.5+6-arm64-v8a.apk',
                  'size': 12345678,
                  'browser_download_url':
                      'https://github.com/moduqishi/grassbag/releases/download/v0.1.5/grassbag-v0.1.5+6-arm64-v8a.apk',
                },
              ],
            }),
          );
        },
      );
      final okRes = await okService.fetchLatestRelease();
      expect(okRes.ok, isTrue);
      expect(seenUris, [
        'https://gh-proxy.com/https://api.github.com/repos/moduqishi/grassbag/releases/latest',
      ]);
      expect(okRes.release?.versionName, '0.1.5');
      expect(okRes.release?.buildNumber, 6);

      // Mirror returns HTML error page -> automatically fails over to direct api.github.com!
      final failoverUris = <String>[];
      final failoverService = AppUpdateService(
        repoSlug: 'moduqishi/grassbag',
        fetcher: (uri, {timeout = const Duration(seconds: 12)}) async {
          failoverUris.add(uri.toString());
          if (uri.host.contains('gh-proxy')) {
            return const AppUpdateHttpResponse(statusCode: 200, body: '<html>502 Bad Gateway</html>');
          }
          return AppUpdateHttpResponse(
            statusCode: 200,
            body: jsonEncode({
              'tag_name': 'v0.2.2',
              'name': 'v0.2.2',
              'assets': [],
            }),
          );
        },
      );
      final failoverRes = await failoverService.fetchLatestRelease();
      expect(failoverRes.ok, isTrue);
      expect(failoverRes.release?.versionName, '0.2.2');
      expect(failoverUris, [
        'https://gh-proxy.com/https://api.github.com/repos/moduqishi/grassbag/releases/latest',
        'https://api.github.com/repos/moduqishi/grassbag/releases/latest',
      ]);

      final emptyService = AppUpdateService(
        repoSlug: 'moduqishi/grassbag',
        fetcher: (_, {timeout = const Duration(seconds: 12)}) async =>
            const AppUpdateHttpResponse(statusCode: 404, body: '{"message":"Not Found"}'),
      );
      final emptyRes = await emptyService.fetchLatestRelease();
      expect(emptyRes.ok, isTrue);
      expect(emptyRes.noReleasePublished, isTrue);

      final rateLimited = AppUpdateService(
        repoSlug: 'moduqishi/grassbag',
        fetcher: (_, {timeout = const Duration(seconds: 12)}) async =>
            const AppUpdateHttpResponse(statusCode: 403, body: '{"message":"rate limit"}'),
      );
      final limitedRes = await rateLimited.fetchLatestRelease();
      expect(limitedRes.ok, isFalse);
      expect(limitedRes.error, contains('受限'));
    });

    test('a standalone bridge never hides a signed App release or pretends to be an APK', () async {
      Map<String, dynamic> release(String tag, {String? apkState, bool draft = false}) => {
        'tag_name': tag,
        'draft': draft,
        'assets': [
          {'name': 'dsh-gbridge.tgz', 'size': 481805, 'state': 'uploaded'},
          if (apkState != null)
            {
              'name': 'grassbag-$tag+12-arm64-v8a.apk',
              'browser_download_url': 'https://github.com/moduqishi/grassbag/releases/download/$tag/grassbag-$tag+12-arm64-v8a.apk',
              'state': apkState,
            },
        ],
      };
      var latest = release('gbridge-android-r4');
      var listed = [
        latest,
        release('dsh-gbridge-desktop-r5'),
        release('runtime-arm64-r4'),
        release('v1.4.1'),
        release('v1.4.9', apkState: 'new'),
        release('v2.0.0', apkState: 'uploaded', draft: true),
        release('v1.3.2', apkState: 'uploaded'),
        release('v1.4.0', apkState: 'uploaded'),
      ];
      final requests = <Uri>[];
      final service = AppUpdateService(
        fetcher: (uri, {timeout = const Duration(seconds: 12)}) async {
          requests.add(uri);
          return AppUpdateHttpResponse(
            statusCode: 200,
            body: jsonEncode(uri.path.endsWith('/latest') ? latest : listed),
          );
        },
      );
      expect(AppReleaseInfo.fromGitHubReleaseJson(latest), isNull);
      expect(AppReleaseInfo.fromGitHubReleaseJson(listed[1]), isNull);
      expect(AppReleaseInfo.fromGitHubReleaseJson(listed[2]), isNull);
      final withApp = await service.fetchLatestRelease(requireAndroidApk: true);
      expect(withApp.ok, isTrue);
      expect(withApp.release?.tagName, 'v1.4.0');
      expect(withApp.release?.apkName, 'grassbag-v1.4.0+12-arm64-v8a.apk');
      expect(requests, hasLength(2));

      // A version-shaped release tag or a package still being uploaded is not
      // an installable Android update. No fake new-version/missing-APK state.
      latest = release('v1.4.1');
      final withoutApkAsLatest = await service.fetchLatestRelease(requireAndroidApk: true);
      expect(withoutApkAsLatest.release?.tagName, 'v1.4.0');
      listed = listed.take(6).toList();
      final onlyBridgeOrIncomplete = await service.fetchLatestRelease(requireAndroidApk: true);
      expect(onlyBridgeOrIncomplete.ok, isTrue);
      expect(onlyBridgeOrIncomplete.noReleasePublished, isTrue);
      expect(onlyBridgeOrIncomplete.release, isNull);

      latest = release('v1.4.2', apkState: 'uploaded');
      requests.clear();
      final appContainingBridge = await service.fetchLatestRelease(requireAndroidApk: true);
      expect(appContainingBridge.release?.tagName, 'v1.4.2');
      expect(requests, hasLength(1)); // One App offer, no separate bridge request.
    });

    test('filters platform-prefixed runtime asset tags case-insensitively', () {
      const runtimeTags = [
        'runtime-arm64-r2',
        'runtime/arm64-r3',
        'ios-runtime-arm64-r2',
        'ios-runtime/arm64-r2',
        'IOS-RUNTIME-arm64-r2',
        'android-runtime-arm64-r1',
        'android-runtime/arm64-r1',
        'macos-runtime-arm64-r1',
        'macos-runtime/arm64-r1',
        '  ios-runtime-arm64-r2  ',
      ];
      for (final tag in runtimeTags) {
        expect(AppReleaseInfo.isRuntimeAssetTag(tag), isTrue, reason: 'Expected runtime tag: $tag');
        expect(
          AppReleaseInfo.fromGitHubReleaseJson({'tag_name': tag, 'assets': const []}),
          isNull,
          reason: 'Expected fromGitHubReleaseJson to ignore runtime tag: $tag',
        );
      }

      const nonRuntimeTags = [
        'v0.2.0',
        'v1.4.2',
        'beta-v1.0.0-rc.1',
        'my-ios-runtime-r1',
      ];
      for (final tag in nonRuntimeTags) {
        expect(AppReleaseInfo.isRuntimeAssetTag(tag), isFalse, reason: 'Unexpected runtime tag: $tag');
      }
    });

    test('non-Android fallback scan skips ios-runtime-* and non-SemVer tags to find real App release', () async {
      Map<String, dynamic> release(
        String tag, {
        bool hasApk = false,
        bool draft = false,
        bool prerelease = false,
      }) => {
        'tag_name': tag,
        'name': tag,
        'draft': draft,
        'prerelease': prerelease,
        'assets': [
          if (hasApk)
            {
              'name': 'grassbag-$tag+20-arm64-v8a.apk',
              'browser_download_url':
                  'https://github.com/moduqishi/grassbag/releases/download/$tag/grassbag-$tag+20-arm64-v8a.apk',
              'state': 'uploaded',
            },
        ],
      };

      final latest = release('ios-runtime-arm64-r2');
      var listed = [
        latest,
        release('android-runtime-arm64-r1'),
        release('macos-runtime/arm64-r1'),
        release('tooling-snapshot-2026'),
        release('v1.5.0', draft: true),
        release('v1.4.5-rc.1', prerelease: true),
        release('v1.3.0'),
        release('v1.4.2'),
      ];
      final requests = <Uri>[];
      final service = AppUpdateService(
        fetcher: (uri, {timeout = const Duration(seconds: 12)}) async {
          requests.add(uri);
          return AppUpdateHttpResponse(
            statusCode: 200,
            body: jsonEncode(uri.path.endsWith('/latest') ? latest : listed),
          );
        },
      );

      final nonAndroidRes = await service.fetchLatestRelease(requireAndroidApk: false);
      expect(nonAndroidRes.ok, isTrue);
      expect(nonAndroidRes.release?.tagName, 'v1.4.2');
      expect(nonAndroidRes.release?.versionName, '1.4.2');
      expect(nonAndroidRes.release?.apkDownloadUrl, isNull);
      expect(requests, hasLength(2));

      // Android still enforces requireAndroidApk: true during fallback scan.
      final androidNoApkRes = await service.fetchLatestRelease(requireAndroidApk: true);
      expect(androidNoApkRes.ok, isTrue);
      expect(androidNoApkRes.noReleasePublished, isTrue);
      expect(androidNoApkRes.release, isNull);

      // When an older SemVer release has an uploaded APK, Android picks it while non-Android picks v1.4.2.
      listed = [
        latest,
        release('tooling-snapshot-2026'),
        release('v1.3.0', hasApk: true),
        release('v1.4.2'),
      ];
      final androidWithApkRes = await service.fetchLatestRelease(requireAndroidApk: true);
      expect(androidWithApkRes.ok, isTrue);
      expect(androidWithApkRes.release?.tagName, 'v1.3.0');
      expect(androidWithApkRes.release?.apkDownloadUrl, isNotNull);

      final nonAndroidLatestRes = await service.fetchLatestRelease(requireAndroidApk: false);
      expect(nonAndroidLatestRes.ok, isTrue);
      expect(nonAndroidLatestRes.release?.tagName, 'v1.4.2');
    });

    test('APK download prioritizes China mirrors (5 mirrors -> GitHub) and fails over automatically', () async {
      const rawApkUrl =
          'https://github.com/moduqishi/grassbag/releases/download/v0.2.2/grassbag-v0.2.2+13-arm64-v8a.apk';
      final candidates = buildAppUpdateDownloadCandidateUris(rawApkUrl);
      expect(candidates.map((u) => u.toString()).toList(), [
        'https://gh-proxy.com/$rawApkUrl',
        'https://gh-proxy.org/$rawApkUrl',
        'https://cdn.gh-proxy.org/$rawApkUrl',
        'https://hk.gh-proxy.org/$rawApkUrl',
        'https://edgeone.gh-proxy.org/$rawApkUrl',
        rawApkUrl,
      ]);

      const labels = ['线路一', '线路二', '线路三', '线路四', '线路五', 'GitHub 直连'];
      expect(candidates.map(formatAppUpdateSourceLabel), labels);
      final custom = buildAppUpdateDownloadCandidateUris(
        rawApkUrl,
        customMirrorUrl: 'https://mirror.example.org/private',
      );
      expect(custom.map(formatAppUpdateSourceLabel), ['线路六', ...labels]);
      expect(formatAppUpdateSourceLabel(Uri.parse('https://objects.githubusercontent.com/file')),
          'GitHub 直连');

      expect(formatAppUpdateDisplayError('SHA256SUMS.txt 中缺少校验值'), 'SHA256SUMS.txt 中缺少校验值');
      expect(formatAppUpdateDisplayError('DNS failure: mirror.example.org'), isNot(contains('example.org')));

      // Non-GitHub URLs stay untouched
      final customCandidates = buildAppUpdateDownloadCandidateUris('http://192.168.1.9:8000/app.apk');
      expect(customCandidates.map((u) => u.toString()).toList(), [
        'http://192.168.1.9:8000/app.apk',
      ]);

      // Simulate gh-proxy.com failure -> automatic failover to gh-proxy.org with source label updates
      final tried = <String>[];
      final sources = <String>[];
      final dlService = AppUpdateService(
        downloader: (
          uri,
          dest, {
          onProgress,
          isCancelled,
          expectedSizeBytes,
          expectedSha256,
          onAbortReady,
        }) async {
          tried.add(uri.toString());
          if (uri.host == 'gh-proxy.com') {
            throw Exception('timeout');
          }
          return dest;
        },
      );
      final saved = await dlService.downloadApk(
        downloadUrl: rawApkUrl,
        destinationPath: '/tmp/test-update.apk',
        onSourceChanged: sources.add,
      );
      expect(saved, '/tmp/test-update.apk');
      expect(tried, [
        'https://gh-proxy.com/$rawApkUrl',
        'https://gh-proxy.org/$rawApkUrl',
      ]);
      expect(sources, ['线路一', '线路二']);
    });

    test('auto speed-test ranks routes by real throughput, picks fastest winner, and fails over to #2', () async {
      const rawApkUrl =
          'https://github.com/moduqishi/grassbag/releases/download/v0.5.1/grassbag-v0.5.1+42-arm64-v8a.apk';
      final triedDownloads = <String>[];
      final sourceEvents = <String>[];
      List<AppUpdateMirrorProbeResult>? observedRanking;

      final service = AppUpdateService(
        prober: (
          uri, {
          required label,
          timeout = const Duration(milliseconds: 4500),
          maxSampleBytes = 256 * 1024,
          maxStreamDuration = const Duration(milliseconds: 1800),
          isCancelled,
          onAbortReady,
        }) async {
          final host = uri.host.toLowerCase();
          if (host == 'gh-proxy.com') {
            // Low TTFB edge proxy, but severely throttled throughput!
            return AppUpdateMirrorProbeResult(
              uri: uri,
              label: label,
              ok: true,
              latencyMs: 35,
              bytesPerSecond: 120 * 1024,
              bytesSampled: 120 * 1024,
            );
          }
          if (host == 'cdn.gh-proxy.org') {
            // Fastest real throughput (#1 winner)
            return AppUpdateMirrorProbeResult(
              uri: uri,
              label: label,
              ok: true,
              latencyMs: 140,
              bytesPerSecond: 8.5 * 1024 * 1024,
              bytesSampled: 256 * 1024,
            );
          }
          if (host == 'github.com') {
            // 2nd fastest throughput (#2 failover)
            return AppUpdateMirrorProbeResult(
              uri: uri,
              label: label,
              ok: true,
              latencyMs: 260,
              bytesPerSecond: 4.2 * 1024 * 1024,
              bytesSampled: 256 * 1024,
            );
          }
          if (host == 'gh-proxy.org') {
            return AppUpdateMirrorProbeResult(
              uri: uri,
              label: label,
              ok: false,
              latencyMs: 4500,
              error: '超时',
            );
          }
          return AppUpdateMirrorProbeResult(
            uri: uri,
            label: label,
            ok: true,
            latencyMs: 180,
            bytesPerSecond: 900 * 1024,
            bytesSampled: 256 * 1024,
          );
        },
        downloader: (
          uri,
          dest, {
          onProgress,
          isCancelled,
          expectedSizeBytes,
          expectedSha256,
          onAbortReady,
        }) async {
          triedDownloads.add(uri.host);
          // Simulate #1 winner dropping mid-stream -> must fail over directly to #2 (github.com)
          if (uri.host == 'cdn.gh-proxy.org') {
            throw const AppUpdateSlowRouteException(20 * 1024);
          }
          return dest;
        },
      );

      final saved = await service.downloadApk(
        downloadUrl: rawApkUrl,
        destinationPath: '/tmp/test-ranked.apk',
        expectedSizeBytes: 45 * 1024 * 1024,
        onSourceChanged: sourceEvents.add,
        onBenchmarkComplete: (r) => observedRanking = r,
      );

      expect(saved, '/tmp/test-ranked.apk');
      expect(observedRanking, isNotNull);
      expect(observedRanking!.first.uri.host, 'cdn.gh-proxy.org');
      expect(observedRanking![1].uri.host, 'github.com');
      expect(observedRanking!.last.ok, isFalse);
      expect(triedDownloads, ['cdn.gh-proxy.org', 'github.com']);
      expect(sourceEvents.first, '正在测速优选最快线路…');
      expect(sourceEvents[1], contains('线路三'));
      expect(sourceEvents[2], contains('GitHub 直连'));

      // Manual route override puts chosen mirror first while retaining fast failover
      triedDownloads.clear();
      await service.downloadApk(
        downloadUrl: rawApkUrl,
        destinationPath: '/tmp/test-preferred.apk',
        preRankedResults: observedRanking,
        preferredRouteUri: 'https://hk.gh-proxy.org/$rawApkUrl',
      );
      expect(triedDownloads, ['hk.gh-proxy.org']);
    });

    test('benchmarkDownloadRoutes aborts hanging mirrors promptly via early-winner cutoff', () async {
      const rawApkUrl =
          'https://github.com/moduqishi/grassbag/releases/download/v0.5.1/grassbag-v0.5.1+42-arm64-v8a.apk';
      var abortedCount = 0;

      final service = AppUpdateService(
        prober: (
          uri, {
          required label,
          timeout = const Duration(milliseconds: 4500),
          maxSampleBytes = 256 * 1024,
          maxStreamDuration = const Duration(milliseconds: 1800),
          isCancelled,
          onAbortReady,
        }) async {
          if (uri.host == 'cdn.gh-proxy.org') {
            return AppUpdateMirrorProbeResult(
              uri: uri,
              label: label,
              ok: true,
              latencyMs: 60,
              bytesPerSecond: 6.0 * 1024 * 1024,
              bytesSampled: 256 * 1024,
            );
          }
          // All other mirrors simulate hanging sockets that listen to abort
          final done = Completer<AppUpdateMirrorProbeResult>();
          onAbortReady?.call(() {
            abortedCount++;
            if (!done.isCompleted) {
              done.complete(
                AppUpdateMirrorProbeResult(uri: uri, label: label, ok: false, error: '已取消'),
              );
            }
          });
          return done.future;
        },
      );

      final sw = Stopwatch()..start();
      final ranked = await service.benchmarkDownloadRoutes(
        downloadUrl: rawApkUrl,
        probeTimeout: const Duration(seconds: 5),
        earlyCutoffGrace: const Duration(milliseconds: 80),
      );
      sw.stop();

      expect(ranked.first.uri.host, 'cdn.gh-proxy.org');
      expect(ranked.first.ok, isTrue);
      expect(abortedCount, greaterThanOrEqualTo(4));
      expect(sw.elapsedMilliseconds, lessThan(1500));
    });

    test('probeAppUpdateMirror validates Range APK magic and rejects HTML/corrupt payloads over real HTTP', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        final validApkChunk = Uint8List(32 * 1024);
        validApkChunk[0] = 0x50; // P
        validApkChunk[1] = 0x4B; // K
        validApkChunk[2] = 0x03;
        validApkChunk[3] = 0x04;
        String? seenRangeHeader;

        server.listen((req) async {
          if (req.uri.path == '/valid.apk') {
            seenRangeHeader = req.headers.value(HttpHeaders.rangeHeader);
            req.response.statusCode = HttpStatus.partialContent;
            req.response.headers.contentType = ContentType('application', 'vnd.android.package-archive');
            req.response.add(validApkChunk);
            await req.response.close();
          } else if (req.uri.path == '/html-block') {
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.html;
            req.response.write('<html><body>Access Denied</body></html>');
            await req.response.close();
          } else {
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.binary;
            req.response.add(Uint8List.fromList(List<int>.filled(4096, 0x41)));
            await req.response.close();
          }
        });

        final base = 'http://${server.address.address}:${server.port}';
        final okRes = await probeAppUpdateMirror(
          Uri.parse('$base/valid.apk'),
          label: '本地测试镜像',
          maxSampleBytes: 32 * 1024,
        );
        expect(okRes.ok, isTrue);
        expect(seenRangeHeader, 'bytes=0-32767');
        expect(okRes.bytesSampled, 32 * 1024);
        expect(okRes.bytesPerSecond, greaterThan(0));

        final htmlRes = await probeAppUpdateMirror(
          Uri.parse('$base/html-block'),
          label: 'HTML 异常页',
        );
        expect(htmlRes.ok, isFalse);

        final corruptRes = await probeAppUpdateMirror(
          Uri.parse('$base/not-apk'),
          label: '损坏载荷',
        );
        expect(corruptRes.ok, isFalse);
        expect(corruptRes.error, contains('APK'));
      }, LoopbackHttpOverrides());
    });
  });

  group('GrassBagController & AppAboutAndUpdateView integration', () {
    testWidgets('detects new release, renders update UI, and respects skip version', (tester) async {
      GrassBagController.disableAutoAppUpdateCheck = true;
      addTearDown(() => GrassBagController.disableAutoAppUpdateCheck = false);

      final container = ProviderContainer();
      addTearDown(container.dispose);

      final ctrl = container.read(appProvider.notifier);
      ctrl.configureAppUpdateServiceForTest(
        AppUpdateService(
          repoSlug: 'moduqishi/grassbag',
          fetcher: (_, {timeout = const Duration(seconds: 12)}) async => AppUpdateHttpResponse(
            statusCode: 200,
            body: jsonEncode({
              'tag_name': 'v0.2.0',
              'name': 'v0.2.0',
              'body': '## 正式版发布\n- 版本：`0.2.0(10)`\n- 全新版本更新体系',
              'html_url': 'https://github.com/moduqishi/grassbag/releases/tag/v0.2.0',
              'assets': [
                {
                  'name': 'grassbag-v0.2.0+10-arm64-v8a.apk',
                  'size': 188 * 1024 * 1024,
                  'browser_download_url': 'https://example.com/grassbag-v0.2.0+10-arm64-v8a.apk',
                },
              ],
            }),
          ),
        ),
      );

      await ctrl.checkForAppUpdate(manual: true);
      expect(container.read(appProvider).hasAppUpdate, isTrue);
      expect(container.read(appProvider).hasUnignoredAppUpdate, isTrue);
      expect(container.read(appProvider).showAppUpdateBanner, isTrue);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
            home: const Scaffold(
              body: SingleChildScrollView(
                child: Padding(
                  padding: EdgeInsets.all(16),
                  child: AppAboutAndUpdateView(),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('当前版本 v0.1.0 (1)'), findsOneWidget);
      expect(find.text('发现新版本 v0.2.0 (10)'), findsOneWidget);
      expect(find.textContaining('188.0 MB'), findsOneWidget);
      expect(find.text('moduqishi/grassbag'), findsOneWidget);

      ctrl.skipAppUpdateVersion('0.2.0+10');
      expect(container.read(appProvider).hasUnignoredAppUpdate, isFalse);
      expect(container.read(appProvider).showAppUpdateBanner, isFalse);

      // Pump past toast & prefs debounce timers before widget tree teardown.
      await tester.pump(const Duration(seconds: 3));
    });

    testWidgets('update chooser keeps route numbers across speed ranking and manual selection',
        (tester) async {
      GrassBagController.disableAutoAppUpdateCheck = true;
      addTearDown(() => GrassBagController.disableAutoAppUpdateCheck = false);

      final container = ProviderContainer();
      addTearDown(container.dispose);

      final ctrl = container.read(appProvider.notifier);
      const rawApkUrl =
          'https://github.com/moduqishi/grassbag/releases/download/v0.5.1/grassbag-v0.5.1+42-arm64-v8a.apk';
      ctrl.configureAppUpdateServiceForTest(
        AppUpdateService(
          repoSlug: 'moduqishi/grassbag',
          fetcher: (_, {timeout = const Duration(seconds: 12)}) async => AppUpdateHttpResponse(
            statusCode: 200,
            body: jsonEncode({
              'tag_name': 'v0.5.1',
              'name': 'v0.5.1',
              'body': '- 自动测速优选镜像',
              'assets': [
                {
                  'name': 'grassbag-v0.5.1+42-arm64-v8a.apk',
                  'size': 45 * 1024 * 1024,
                  'browser_download_url': rawApkUrl,
                },
              ],
            }),
          ),
          prober: (
            uri, {
            required label,
            timeout = const Duration(milliseconds: 4500),
            maxSampleBytes = 256 * 1024,
            maxStreamDuration = const Duration(milliseconds: 1800),
            isCancelled,
            onAbortReady,
          }) async {
            if (uri.host == 'edgeone.gh-proxy.org') {
              throw StateError('offline: $uri');
            }
            final bps = uri.host == 'hk.gh-proxy.org' ? 9.2 * 1024 * 1024 : 1.0 * 1024 * 1024;
            return AppUpdateMirrorProbeResult(
              uri: uri,
              label: label,
              ok: true,
              latencyMs: 90,
              bytesPerSecond: bps,
              bytesSampled: 256 * 1024,
            );
          },
        ),
      );

      await ctrl.checkForAppUpdate(manual: true);
      final ranked = await ctrl.probeAppUpdateMirrors(force: true);
      expect(ranked, isNotEmpty);
      expect(ranked.first.uri.host, 'hk.gh-proxy.org');
      expect(container.read(appProvider).appUpdateMirrorResults.first.label, '线路四');
      expect(container.read(appProvider).appUpdatePreferredMirrorUri, isNull);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
            home: Scaffold(
              body: Consumer(
                builder: (context, ref, _) => TextButton(
                  onPressed: () => showAppUpdateSheet(context, ref),
                  child: const Text('打开更新'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开更新'));
      await tester.pumpAndSettle();
      for (final label in ['线路一', '线路二', '线路三', '线路四', '线路五', 'GitHub 直连']) {
        expect(find.text(label), findsOneWidget);
      }
      expect(find.textContaining(RegExp(r'gh-proxy|ghfast|EdgeOne|香港镜像|CDN 镜像')), findsNothing);
      expect(find.text('线路不可用，请稍后重试或切换线路'), findsOneWidget);
      expect(find.text('最快'), findsOneWidget);
      await tester.ensureVisible(find.text('线路二'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('线路二'));
      await tester.pumpAndSettle();
      expect(find.text('手动指定'), findsOneWidget);
      expect(container.read(appProvider).appUpdatePreferredMirrorUri, 'https://gh-proxy.org/$rawApkUrl');

      ctrl.selectAppUpdateMirror(null);
      await tester.pump(const Duration(seconds: 3));
      expect(container.read(appProvider).appUpdatePreferredMirrorUri, isNull);
    });
  });
}
