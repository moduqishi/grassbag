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

Map<String, dynamic> appRelease({String? advertisedDigest = _apkHash, bool marker = true}) {
  const folder = 'https://github.com/moduqishi/grassbag/releases/download/v1.3.8/';
  return {
    'tag_name': 'v1.3.8',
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
