import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/services/app_update_service.dart';
import 'package:grassbag/services/app_update_transport.dart';
import 'package:grassbag/services/dsh_registry_update.dart';

const _apk = 'grassbag-v1.3.8+129-arm64-v8a.apk';
const _apkHash = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _bridgeHash = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
const _beforeHash = 'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc';

AppUpdateHttpResponse respond(Object json) =>
    AppUpdateHttpResponse(statusCode: 200, body: jsonEncode(json));

Map<String, dynamic> appRelease({
  String? advertisedDigest = _apkHash,
  bool marker = true,
  String tag = 'v1.3.8',
}) {
  final folder = 'https://github.com/moduqishi/grassbag/releases/download/${Uri.encodeComponent(tag)}/';
  return {
    'tag_name': tag,
    'published_at': '2026-12-15T18:00:00Z',
    'body': '- APK SHA-256: `$_apkHash`\n'
        '${marker ? "<!-- grassbag-android-bridge-v1 apk=$_apkHash bridge=$_bridgeHash version=0.2.9 -->" : ""}',
    'assets': [
      {'name': _apk, 'browser_download_url': '$folder${Uri.encodeComponent(_apk)}',
        if (advertisedDigest != null) 'digest': 'sha256:$advertisedDigest'},
      {'name': 'SHA256SUMS.txt', 'browser_download_url': '${folder}SHA256SUMS.txt'},
    ],
  };
}

Future<LocalBridgeReleaseCheck> checkBridge(
  List<Object> releases, {
  String installed = _beforeHash,
  bool bundled = true,
  String appVersion = '1.3.7',
  int appBuild = 128,
}) {
  final service = AppUpdateService(fetcher: (uri, {timeout = const Duration(seconds: 6)}) async {
    expect(uri.host, 'api.github.com');
    expect(uri.path, '/repos/moduqishi/grassbag/releases');
    return respond(releases);
  });
  return service.checkOfficialAndroidBridge(
    installedArchiveSha256: installed, isBundledActiveSlot: bundled,
    currentAppVersion: appVersion, currentAppBuild: appBuild,
  );
}

void main() {
  test('Android checks only compact public tags, stable channel does not follow next', () async {
    final uris = <Uri>[];
    final service = DshRegistryUpdate(fetch: (uri, _) async {
      uris.add(uri);
      return respond({'latest': '0.3.0-rc.2', 'next': '0.3.0-rc.10'});
    });
    final stable = await service.check('0.2.2');
    expect(stable.recommendedVersion, '0.3.0-rc.2');
    expect(uris.single.host, 'registry.npmjs.org');
    expect(uris.single.path.endsWith('/dist-tags'), isTrue);
    expect((await service.check('0.3.0-rc.9')).recommendedVersion, '0.3.0-rc.10');
    expect((await service.check('0.3.0')).hasUpdate, isFalse);
  });

  test('Android core detects HTML, HTTP, bad tags and timeout, then reads legacy wrapped mirror JSON', () async {
    for (final failure in [
      (_) async => const AppUpdateHttpResponse(statusCode: 200, body: '<html>proxy</html>'),
      (_) async => const AppUpdateHttpResponse(statusCode: 403, body: ''),
      (_) async => respond({'latest': 'not a release'}),
      (_) => Completer<AppUpdateHttpResponse>().future,
    ]) {
      final service = DshRegistryUpdate(budget: const Duration(milliseconds: 35), fetch: (uri, _) async {
        if (uri.host == 'registry.npmjs.org') return await failure(uri);
        return respond({'dist-tags': {'latest': '0.3.0-rc.2', 'next': '0.3.0-rc.2'}});
      });
      final result = await service.check('0.2.2-rc.5');
      expect(result.error, isNull);
      expect(result.hasUpdate, isTrue);
      expect(result.recommendedVersion, '0.3.0-rc.2');
    }
  });

  test('Android offline and invalid installed version are never reported as up to date', () async {
    final service = DshRegistryUpdate(fetch: (_, __) async => throw StateError('no route'));
    final failed = await service.check('0.3.0-rc.2');
    expect(failed.error, contains('官方 npm：连接失败；备用来源：连接失败'));
    expect(failed.latestVersion, isEmpty);
    expect((await service.check('检测中')).error, contains('尚未识别'));
  });

  test('only an official App APK with exact coverage can replace a separate bridge notice', () async {
    final offer = await checkBridge([appRelease()]);
    expect(offer.app?.tagName, 'v1.3.8');
    final same = await checkBridge([appRelease()], installed: _bridgeHash);
    expect(same.app, isNull);
    expect(same.sameBuild, isTrue);
    expect(offer.sameBuild, isFalse);
    expect((await checkBridge([appRelease()], installed: '')).message, contains('历史构建校验记录'));
    expect((await checkBridge([appRelease()], bundled: false)).app, isNull);
    expect((await checkBridge([appRelease()], appVersion: '1.3.8', appBuild: 129)).app, isNull);
  });

  test('bridge check cannot offer an older APK based on an unparseable installed version', () async {
    final release = appRelease();
    final unknown = await checkBridge([release], appVersion: '1.3.9 (local QA)', appBuild: 130);
    expect(unknown.error, isTrue);
    expect(unknown.sameBuild, isFalse);
    expect(unknown.app, isNull);
    expect(unknown.message, contains('无法核对本机 App 版本'));

    // Independently verified identity does not require an App version comparison.
    final equal = await checkBridge([release], installed: _bridgeHash, appVersion: '版本未知');
    expect(equal.sameBuild, isTrue);
    expect(equal.error, isFalse);
    expect(equal.app, isNull);
  });

  test('unknown official Android version never implies latest or an older fallback APK', () async {
    final malformed = appRelease(tag: 'custom-android');
    final valid = appRelease();
    for (final releases in [
      [malformed],
      [valid, malformed],
      [malformed, valid],
    ]) {
      final outcome = await checkBridge(releases, installed: _bridgeHash);
      expect(outcome.error, isTrue);
      expect(outcome.sameBuild, isFalse);
      expect(outcome.app, isNull);
      expect(outcome.message, contains('无法核对官方 Android 发行版本'));
    }

    // Platform-prefixed runtime releases (e.g. ios-runtime-*) are not Android App
    // releases and must still be ignored without triggering fail-closed errors.
    final withRuntime = await checkBridge([
      {'tag_name': 'ios-runtime-arm64-r2', 'assets': const <Map<String, dynamic>>[]},
      valid,
    ]);
    expect(withRuntime.error, isFalse);
    expect(withRuntime.app?.tagName, 'v1.3.8');
  });

  test('known official App build ordering is preserved when the version name matches', () async {
    final release = appRelease();
    final older = await checkBridge([release], appVersion: '1.3.8', appBuild: 128);
    final newer = await checkBridge([release], appVersion: '1.3.8', appBuild: 130);
    expect(older.app?.buildNumber, 129);
    expect(older.error, isFalse);
    expect(newer.app, isNull);
    expect(newer.sameBuild, isFalse);
  });

  test('bridge metadata request errors never produce confirmation or an App candidate', () async {
    for (final behavior in <Future<AppUpdateHttpResponse> Function()>[
      () async => throw StateError('offline'),
      () async => const AppUpdateHttpResponse(statusCode: 503, body: ''),
      () => Completer<AppUpdateHttpResponse>().future,
    ]) {
      final service = AppUpdateService(fetcher: (_, {timeout = const Duration(seconds: 6)}) => behavior());
      final outcome = await service.checkOfficialAndroidBridge(
        installedArchiveSha256: _beforeHash,
        isBundledActiveSlot: true,
        currentAppVersion: '1.3.7',
        currentAppBuild: 128,
        timeout: const Duration(milliseconds: 20),
      );
      expect(outcome.error, isTrue);
      expect(outcome.sameBuild, isFalse);
      expect(outcome.app, isNull);
    }
  });

  test('missing coverage, mismatched asset and desktop archives never claim an Android bridge update', () async {
    final wrong = await checkBridge([appRelease(advertisedDigest: _beforeHash)]);
    expect(wrong.error, isTrue);
    expect(wrong.sameBuild, isFalse);
    expect(wrong.app, isNull);
    expect((await checkBridge([appRelease(marker: false)])).message, contains('未公布'));
    final desktop = await checkBridge([
      {'tag_name': 'gbridge-0.3.0', 'assets': [{'name': 'dsh-gbridge.tgz', 'digest': 'sha256:$_bridgeHash'}]},
    ]);
    expect(desktop.app, isNull);
    expect(desktop.message, contains('未提供经验证'));
  });
}
