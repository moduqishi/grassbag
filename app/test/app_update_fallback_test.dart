import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/main.dart' show GrassBagApp;
import 'package:grassbag/services/app_update_service.dart';
import 'package:grassbag/services/app_update_transport.dart';
import 'package:grassbag/services/sha256_util.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/settings/settings_page.dart';
import 'package:grassbag/ui/shell/grassbag_shell.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/loopback_http.dart';

const _name = 'grassbag-v90.0.0+723-arm64-v8a.apk';
// Only a route identity. No fixture ever opens this URL or any of its mirrors.
const _url = 'https://github.com/fixture/grassbag/releases/download/v90.0.0/$_name';
const _sums = 'https://github.com/fixture/grassbag/releases/download/v90.0.0/SHA256SUMS.txt';
const _bytes = 16384;

// ZIP-shaped bytes, never an installable package.
final _payload = [0x50, 0x4b, 0x03, 0x04, ...List<int>.filled(_bytes - 4, 0x6b)];
final _digest = sha256HexBytes(_payload);

Map<String, dynamic> _release() => {
      'tag_name': 'v90.0.0',
      'name': '合成更新',
      'body': '官方格式的离线测试载荷',
      'assets': [
        {'name': _name, 'size': _bytes, 'browser_download_url': _url},
        {'name': 'SHA256SUMS.txt', 'size': 95, 'browser_download_url': _sums},
      ],
    };

Future<void> _frames(WidgetTester t) async {
  await t.pump();
  for (final dt in [16, 60, 120, 380]) {
    await t.pump(Duration(milliseconds: dt));
  }
  expect(t.takeException(), isNull);
}

Future<void> _tap(WidgetTester t, String label) async {
  final match = find.text(label).first;
  expect(match, findsOneWidget);
  await Scrollable.ensureVisible(t.element(match), alignment: .5);
  await _frames(t);
  expect(match.hitTestable(), findsOneWidget);
  await t.tap(match);
  await _frames(t);
}

void main() {
  test('real fallback drops a failed SHA-256 artifact before receiving the next local line', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final dir = await Directory.systemTemp.createTemp('grassbag-update-fixture-');
      final destination = File('${dir.path}/grassbag-fixture.apk');
      final partial = File('${destination.path}.part');
      final requests = <String>[];
      addTearDown(() async {
        await server.close(force: true);
        await dir.delete(recursive: true);
      });
      server.listen((request) async {
        final path = request.uri.path;
        requests.add(path);
        request.response.headers.contentType = ContentType.binary;
        request.response.contentLength = _bytes;
        final data = List<int>.of(_payload);
        if (path == '/bad.apk') data[data.length - 1] ^= 1;
        request.response.add(data);
        await request.response.close();
      });
      final routes = <String>[];
      final svc = AppUpdateService(
        downloader: (uri, path,
            {onProgress, isCancelled, expectedSizeBytes, expectedSha256, onAbortReady}) async {
          final label = formatAppUpdateSourceLabel(uri);
          routes.add(label);
          expect(destination.existsSync(), isFalse);
          expect(partial.existsSync(), isFalse);
          if (label != '线路一' && label != '线路二') fail('unexpected fixture route');
          final leaf = label == '线路一' ? 'bad' : 'good';
          return downloadAppUpdateApk(
            Uri.parse('http://127.0.0.1:${server.port}/$leaf.apk'),
            path,
            expectedSizeBytes: expectedSizeBytes,
            expectedSha256: expectedSha256,
            onProgress: onProgress,
            isCancelled: isCancelled,
            onAbortReady: onAbortReady,
          );
        },
      );
      final result = await svc.downloadApk(
        downloadUrl: _url,
        destinationPath: destination.path,
        expectedSizeBytes: _bytes,
        expectedSha256: _digest,
      );
      expect(requests, ['/bad.apk', '/good.apk']);
      expect(routes, ['线路一', '线路二']);
      expect(result, destination.path);
      expect(sha256HexBytes(await destination.readAsBytes()), _digest);
      expect(partial.existsSync(), isFalse);
    }, LoopbackHttpOverrides());
  });

  testWidgets('Android settings resets progress when a failed line falls back and supports offline retry',
      (t) async {
    GrassBagController.disableAutoAppUpdateCheck = true;
    addTearDown(() => GrassBagController.disableAutoAppUpdateCheck = false);
    SharedPreferences.setMockInitialValues({});
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(412, 915);
    addTearDown(t.view.reset);

    final firstHashReject = Completer<void>();
    final secondOffline = Completer<void>();
    final finishRetry = Completer<void>();
    final downloadLabels = <String>[];
    final checks = <Uri>[];
    final installs = <Map<Object?, Object?>>[];
    const fixturePath = '/tmp/synthetic-updates/grassbag-90.0.0_723.apk';
    var retry = false;
    var offline = false;

    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const native = MethodChannel('dev.grassbag/native');
    messenger.setMockMethodCallHandler(native, (call) async {
      switch (call.method) {
        case 'app.getVersion':
          return {'versionName': '1.0.0', 'buildNumber': 1, 'packageName': 'test-only'};
        case 'app.getUpdatesDir':
          return '/tmp/synthetic-updates';
        case 'app.installApk':
          installs.add(Map<Object?, Object?>.from(call.arguments as Map));
          // A native response only. No bridge or installer is invoked in the fixture.
          return 'permission_required';
        case 'device.openUrl':
          fail('must not open a website');
        default:
          return null;
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(native, null));

    final ctrl = GrassBagController();
    final container = ProviderContainer(overrides: [appProvider.overrideWith((_) => ctrl)]);
    addTearDown(container.dispose);
    ctrl.setGlassTier(GrassBagGlassTier.solid);
    ctrl.state = ctrl.state.copyWith(onboardingCompleted: true);
    ctrl.configureAppUpdateServiceForTest(AppUpdateService(
      fetcher: (uri, {timeout = const Duration(seconds: 12)}) async {
        checks.add(uri);
        if (offline) throw const SocketException('fixture offline');
        if (uri.path.endsWith('SHA256SUMS.txt')) {
          return AppUpdateHttpResponse(statusCode: 200, body: '$_digest  $_name');
        }
        return AppUpdateHttpResponse(statusCode: 200, body: jsonEncode(_release()));
      },
      prober: (uri,
              {required label,
              timeout = const Duration(seconds: 4),
              maxSampleBytes = 524288,
              maxStreamDuration = const Duration(seconds: 5),
              isCancelled,
              onAbortReady}) async =>
          AppUpdateMirrorProbeResult(
              uri: uri, label: label, ok: true, bytesSampled: 4096, latencyMs: 80, bytesPerSecond: 51200),
      downloader: (uri, path,
          {onProgress, isCancelled, expectedSizeBytes, expectedSha256, onAbortReady}) async {
        final label = formatAppUpdateSourceLabel(uri);
        downloadLabels.add(label);
        expect(expectedSizeBytes, _bytes);
        expect(expectedSha256, _digest);
        expect(path, fixturePath);
        if (retry) {
          expect(label, '线路三');
          onProgress?.call(_bytes ~/ 2, _bytes);
          await finishRetry.future;
          return path;
        }
        switch (label) {
          case '线路一':
            // The body got here completely but failed verification.
            onProgress?.call(_bytes, _bytes);
            await firstHashReject.future;
            throw const FormatException('合成 APK SHA-256 不匹配');
          case '线路二':
            // No bytes from the next line while it awaits headers.
            await secondOffline.future;
        }
        throw const SocketException('fixture offline');
      },
    ));
    await t.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const GrassBagApp(skipLaunchGate: true),
    ));
    await _frames(t);
    final nav = Navigator.of(t.element(find.byType(GrassBagShell)));
    unawaited(nav.push(MaterialPageRoute<void>(
      builder: (_) =>
          SettingsPage(initialSection: SettingsSection.about, onOpenWebUi: () => fail('not applicable')),
    )));
    await _frames(t);
    await ctrl.checkForAppUpdate(manual: false);
    await _frames(t);
    await _tap(t, '去更新');
    for (final label in ['线路一', '线路二', '线路三', 'GitHub 直连']) {
      expect(find.text(label), findsOneWidget);
    }
    await _tap(t, '线路一');
    await _tap(t, '下载并安装新版本');
    expect(find.textContaining('正在通过 线路一'), findsWidgets);
    expect(find.text('100%'), findsWidgets);
    expect(ctrl.state.appUpdateDownloadBytes, _bytes);
    expect(ctrl.state.appUpdateLocalApkPath, isNull);
    expect(installs, isEmpty);

    firstHashReject.complete();
    await _frames(t);
    expect(downloadLabels, ['线路一', '线路二']);
    expect(find.textContaining('正在通过 线路二'), findsWidgets);
    expect(find.text('0%'), findsWidgets,
        reason:
            'fallback displayed ${ctrl.state.appUpdateDownloadBytes} bytes, fraction ${ctrl.state.appUpdateDownloadProgress}');
    expect(find.text('100%'), findsNothing);
    expect(ctrl.state.appUpdateDownloadBytes, 0);
    expect(ctrl.state.appUpdateLocalApkPath, isNull);
    expect(installs, isEmpty);

    secondOffline.complete();
    await _frames(t);
    expect(find.textContaining('APK 下载失败'), findsWidgets);
    expect(find.text('下载并安装新版本'), findsOneWidget);
    expect(installs, isEmpty);
    retry = true;
    await _tap(t, '线路三');
    final button = find.text('下载并安装新版本');
    await Scrollable.ensureVisible(t.element(button), alignment: .5);
    await _frames(t);
    final point = t.getCenter(button);
    final beforeRetry = downloadLabels.length;
    await t.tapAt(point);
    await t.tapAt(point);
    await _frames(t);
    expect(downloadLabels.skip(beforeRetry), ['线路三']);
    expect(find.textContaining('正在通过 线路三'), findsWidgets);
    expect(find.text('50%'), findsWidgets);
    finishRetry.complete();
    await _frames(t);
    expect(installs, [
      {'path': fixturePath, 'expectedSha256': _digest}
    ]);
    expect(find.text('立即安装已下载 APK'), findsOneWidget);

    // When the OS asks the user to authorize installing, going back offline
    // must reuse the same verified cached package rather than download again.
    offline = true;
    final beforeOffline = checks.length;
    await _tap(t, '立即安装已下载 APK');
    expect(checks.length, beforeOffline);
    expect(downloadLabels.skip(beforeRetry), ['线路三']);
    expect(installs, List.filled(2, {'path': fixturePath, 'expectedSha256': _digest}));
    expect(find.textContaining(RegExp(r'gh-proxy|ghfast|fixture/grassbag')), findsNothing);
    await t.pumpWidget(const SizedBox.shrink());
    await t.pump(const Duration(seconds: 15));
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));
}
