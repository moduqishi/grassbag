import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/services/app_update_service.dart';
import 'package:grassbag/services/app_update_transport.dart';
import 'package:grassbag/services/app_update_transport_io.dart'
    show
        assertSafeAppUpdateResolvedHost,
        debugAppUpdateHostLookupOverride,
        isAppUpdateGitHubHost,
        resolveSafeAppUpdateRedirectUri;
import 'package:grassbag/services/models_dev_service.dart';
import 'package:grassbag/services/native_bridge.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/loopback_http.dart';

const _kChannel = MethodChannel('dev.grassbag/native');

String _buildModelsJson(String modelId, String modelName, {int context = 128000}) {
  return jsonEncode({
    'openai': {
      'id': 'openai',
      'name': 'OpenAI',
      'models': {
        modelId: {
          'id': modelId,
          'name': modelName,
          'reasoning': true,
          'limit': {'context': context, 'output': 16384},
        },
      },
    },
  });
}

class _FakeHttpHeaders implements HttpHeaders {
  final Map<String, List<String>> _map = <String, List<String>>{};

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    _map[name.toLowerCase()] = <String>[value.toString()];
  }

  @override
  String? value(String name) => _map[name.toLowerCase()]?.first;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeRedirectResponse extends Stream<List<int>> implements HttpClientResponse {
  _FakeRedirectResponse(this.statusCode, this.headers);

  @override
  final int statusCode;

  @override
  final HttpHeaders headers;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    return const Stream<List<int>>.empty().listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeRedirectRequest implements HttpClientRequest {
  _FakeRedirectRequest(this._response);

  final HttpClientResponse _response;

  @override
  bool followRedirects = true;

  @override
  final HttpHeaders headers = _FakeHttpHeaders();

  @override
  Future<HttpClientResponse> close() async => _response;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeDowngradeHttpClient implements HttpClient {
  _FakeDowngradeHttpClient(this.requestedUris, this.redirectLocation);

  final List<Uri> requestedUris;
  final String redirectLocation;

  @override
  Duration? connectionTimeout;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    requestedUris.add(url);
    final headers = _FakeHttpHeaders()..set(HttpHeaders.locationHeader, redirectLocation);
    return _FakeRedirectRequest(_FakeRedirectResponse(302, headers));
  }

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _DowngradeHttpOverrides extends HttpOverrides {
  _DowngradeHttpOverrides(this.requestedUris, this.redirectLocation);

  final List<Uri> requestedUris;
  final String redirectLocation;

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    return _FakeDowngradeHttpClient(requestedUris, redirectLocation);
  }
}

class _FakeJsonResponse extends Stream<List<int>> implements HttpClientResponse {
  _FakeJsonResponse(this.statusCode, this._bodyBytes, this.headers);

  @override
  final int statusCode;

  final List<int> _bodyBytes;

  @override
  final HttpHeaders headers;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    return Stream<List<int>>.fromIterable(<List<int>>[_bodyBytes]).listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _HeaderCapturingHttpClient implements HttpClient {
  _HeaderCapturingHttpClient(this.capturedHeadersByUri);

  final Map<Uri, Map<String, String>> capturedHeadersByUri;

  @override
  Duration? connectionTimeout;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    final reqHeaders = _FakeHttpHeaders();
    final respHeaders = _FakeHttpHeaders()
      ..set(HttpHeaders.contentTypeHeader, 'application/json');
    final resp = _FakeJsonResponse(200, utf8.encode('{"ok":true}'), respHeaders);
    return _CapturingRequest(url, reqHeaders, resp, capturedHeadersByUri);
  }

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _CapturingRequest implements HttpClientRequest {
  _CapturingRequest(
    this._uri,
    this.headers,
    this._response,
    this._capturedHeadersByUri,
  );

  final Uri _uri;
  final HttpClientResponse _response;
  final Map<Uri, Map<String, String>> _capturedHeadersByUri;

  @override
  bool followRedirects = true;

  @override
  final _FakeHttpHeaders headers;

  @override
  Future<HttpClientResponse> close() async {
    _capturedHeadersByUri[_uri] = <String, String>{
      for (final entry in headers._map.entries) entry.key: entry.value.join(', '),
    };
    return _response;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _HeaderCapturingHttpOverrides extends HttpOverrides {
  _HeaderCapturingHttpOverrides(this.capturedHeadersByUri);

  final Map<Uri, Map<String, String>> capturedHeadersByUri;

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    return _HeaderCapturingHttpClient(capturedHeadersByUri);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('P0 Hardware Vault plaintext downgrade blocking & batch migration', () {
    setUp(() {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      GrassBagStorage.instance.resetCacheForTest();
      GrassBagNativeBridge.useWebSecretFallbackForTest = false;
      GrassBagNativeBridge.instance.setPluginVerifiedForTest(false);
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_kChannel, null);
      debugDefaultTargetPlatformOverride = null;
      GrassBagNativeBridge.useWebSecretFallbackForTest = false;
      GrassBagNativeBridge.instance.setPluginVerifiedForTest(false);
      GrassBagStorage.instance.resetCacheForTest();
    });

    test('never downgrades to plaintext SharedPreferences when native vault.put fails or returns null',
        () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final bridge = GrassBagNativeBridge.instance;
      bridge.setPluginVerifiedForTest(true);

      var mode = 'false';
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_kChannel, (call) async {
        if (call.method == 'vault.put') {
          if (mode == 'false') return false;
          if (mode == 'null') return null;
          if (mode == 'platform_error') {
            throw PlatformException(code: 'VAULT_LOCKED', message: 'Keystore locked');
          }
          return true;
        }
        return null;
      });

      // 1) vault.put returns false -> refused, zero plaintext stored
      expect(await bridge.putSecretStrict('host_token_h1', 'super-secret-1'), isFalse);
      expect(await GrassBagStorage.instance.loadWebSecret('host_token_h1'), isNull);

      // 2) vault.put returns null -> refused, zero plaintext stored
      mode = 'null';
      await bridge.putSecret('host_cookie_h1', 'session=secret-2');
      expect(await GrassBagStorage.instance.loadWebSecret('host_cookie_h1'), isNull);

      // 3) vault.put throws PlatformException even before prior verification -> refused, zero plaintext stored
      bridge.setPluginVerifiedForTest(false);
      mode = 'platform_error';
      expect(await bridge.putSecretStrict('gb_miniapp_kc_app1', 'kc-secret-3'), isFalse);
      expect(bridge.isPluginVerified, isTrue);
      expect(await GrassBagStorage.instance.loadWebSecret('gb_miniapp_kc_app1'), isNull);
    });

    test('getSecretsBatch migrates legacy plaintext entries to vault.put and purges plaintext on success',
        () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final bridge = GrassBagNativeBridge.instance;
      bridge.setPluginVerifiedForTest(true);

      // Seed legacy plaintext secrets in SharedPreferences
      await GrassBagStorage.instance.saveWebSecret('host_token_old', 'legacy-tok-1');
      await GrassBagStorage.instance.saveWebSecret('host_cookie_fail', 'legacy-ck-fail');
      await GrassBagStorage.instance.saveWebSecret('host_token_both', 'stale-plaintext');

      final migratedWrites = <String, String>{};
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_kChannel, (call) async {
        switch (call.method) {
          case 'vault.getBatch':
            return <Object?, Object?>{
              'host_token_both': 'hardware-secret',
            };
          case 'vault.put':
            final args = Map<Object?, Object?>.from(call.arguments as Map);
            final k = args['key']!.toString();
            final v = args['value']!.toString();
            if (k == 'host_cookie_fail') return false;
            migratedWrites[k] = v;
            return true;
          default:
            return null;
        }
      });

      final batch = await bridge.getSecretsBatch([
        'host_token_old',
        'host_cookie_fail',
        'host_token_both',
        'missing_key',
      ]);

      expect(batch['host_token_old'], 'legacy-tok-1');
      expect(batch['host_cookie_fail'], 'legacy-ck-fail');
      expect(batch['host_token_both'], 'hardware-secret');
      expect(batch['missing_key'], isNull);

      // Allow unawaited migration loop to settle
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(migratedWrites, {'host_token_old': 'legacy-tok-1'});
      // Successfully migrated key is purged from plaintext SharedPreferences
      expect(await GrassBagStorage.instance.loadWebSecret('host_token_old'), isNull);
      // Key already present in hardware vault also has its stale plaintext purged
      expect(await GrassBagStorage.instance.loadWebSecret('host_token_both'), isNull);
      // Key whose vault.put returned false keeps its legacy copy so credentials are not lost
      expect(await GrassBagStorage.instance.loadWebSecret('host_cookie_fail'), 'legacy-ck-fail');
    });
  });

  group('P0 Update supply-chain: HTTPS downgrade guard, redirect limit & cross-origin checksum anchor',
      () {
    setUp(() {
      debugAppUpdateHostLookupOverride = (String host) async {
        switch (host) {
          case 'api.github.com':
            return <InternetAddress>[InternetAddress('140.82.112.6')];
          case 'evil.test':
          case 'mirror.example.org':
            return <InternetAddress>[InternetAddress('93.184.216.34')];
          default:
            throw StateError('Unexpected unmocked DNS lookup in unit test: $host');
        }
      };
    });

    tearDown(() {
      debugAppUpdateHostLookupOverride = null;
    });

    test('resolveSafeAppUpdateRedirectUri blocks https->http downgrade and non-http schemes', () {
      final base = Uri.parse('https://api.github.com/repos/moduqishi/grassbag/releases/latest');

      expect(
        resolveSafeAppUpdateRedirectUri(base, '/v2/releases/latest'),
        Uri.parse('https://api.github.com/v2/releases/latest'),
      );
      expect(
        resolveSafeAppUpdateRedirectUri(base, '//mirror.example.org/latest.json'),
        Uri.parse('https://mirror.example.org/latest.json'),
      );
      expect(
        () => resolveSafeAppUpdateRedirectUri(base, 'http://evil.example.org/latest.json'),
        throwsA(isA<HttpException>()),
      );
      expect(
        () => resolveSafeAppUpdateRedirectUri(base, 'HTTP://evil.example.org/latest.json'),
        throwsA(isA<HttpException>()),
      );
      expect(
        () => resolveSafeAppUpdateRedirectUri(base, 'file:///etc/passwd'),
        throwsA(isA<HttpException>()),
      );
      expect(
        () => resolveSafeAppUpdateRedirectUri(base, 'ftp://evil.example.org/app.apk'),
        throwsA(isA<HttpException>()),
      );
      expect(
        () => resolveSafeAppUpdateRedirectUri(base, 'https:///no-host.apk'),
        throwsA(isA<HttpException>()),
      );
      expect(
        () => resolveSafeAppUpdateRedirectUri(base, '//'),
        throwsA(isA<HttpException>()),
      );
      expect(
        () => resolveSafeAppUpdateRedirectUri(base, '   '),
        throwsA(isA<HttpException>()),
      );
    });

    test('isAppUpdateGitHubHost and fetchAppUpdateJson strictly validate host and reject path spoofing',
        () async {
      expect(isAppUpdateGitHubHost(Uri.parse('https://github.com/moduqishi/grassbag')), isTrue);
      expect(
        isAppUpdateGitHubHost(Uri.parse('https://api.github.com/repos/moduqishi/grassbag/releases/latest')),
        isTrue,
      );
      expect(
        isAppUpdateGitHubHost(Uri.parse('https://API.GITHUB.COM/repos/moduqishi/grassbag/releases/latest')),
        isTrue,
      );
      expect(
        isAppUpdateGitHubHost(Uri.parse('https://evil.test/github.com/repos/moduqishi/grassbag/releases/latest')),
        isFalse,
      );
      expect(
        isAppUpdateGitHubHost(Uri.parse('https://github.com.evil.test/releases/latest')),
        isFalse,
      );
      expect(
        isAppUpdateGitHubHost(Uri.parse('https://notgithub.com/releases/latest')),
        isFalse,
      );

      final captured = <Uri, Map<String, String>>{};
      final officialUri = Uri.parse('https://api.github.com/repos/moduqishi/grassbag/releases/latest');
      final spoofedUri = Uri.parse('https://evil.test/github.com/repos/moduqishi/grassbag/releases/latest');

      await HttpOverrides.runWithHttpOverrides(() async {
        final officialResp = await fetchAppUpdateJson(officialUri);
        expect(officialResp.statusCode, 200);
        final spoofedResp = await fetchAppUpdateJson(spoofedUri);
        expect(spoofedResp.statusCode, 200);
      }, _HeaderCapturingHttpOverrides(captured));

      expect(captured[officialUri]?['accept'], 'application/vnd.github+json');
      expect(captured[officialUri]?['x-github-api-version'], '2022-11-28');
      expect(captured[spoofedUri]?['accept'], 'application/json');
      expect(captured[spoofedUri]?.containsKey('x-github-api-version'), isFalse);
    });

    test('probeAppUpdateMirror rejects file://, ftp://, uppercase HTTP:// downgrade, and empty-host redirects',
        () async {
      final startUri = Uri.parse('https://mirror.example.org/grassbag.apk');
      final maliciousRedirects = <({String location, String expectedError})>[
        (location: 'file:///etc/passwd', expectedError: '不支持的重定向协议'),
        (location: 'ftp://evil.example.org/grassbag.apk', expectedError: '不支持的重定向协议'),
        (location: 'HTTP://downgraded.evil.test/grassbag.apk', expectedError: 'HTTPS 降级重定向'),
        (location: 'https:///missing-host.apk', expectedError: '缺少主机名'),
        (location: '//', expectedError: '缺少主机名'),
      ];

      for (final testCase in maliciousRedirects) {
        final requested = <Uri>[];
        final result = await HttpOverrides.runWithHttpOverrides(
          () => probeAppUpdateMirror(startUri, label: '镜像测试'),
          _DowngradeHttpOverrides(requested, testCase.location),
        );

        expect(result.ok, isFalse, reason: 'Location ${testCase.location} must be rejected');
        expect(
          result.error,
          contains(testCase.expectedError),
          reason: 'Location ${testCase.location} should surface safe redirect error',
        );
        expect(
          requested,
          [startUri],
          reason: 'Must abort before issuing a request to ${testCase.location}',
        );
      }
    });

    test('downloadAppUpdateApk rejects file://, ftp://, uppercase HTTP:// downgrade, and empty-host redirects',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('gb_update_redirect_test_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final startUri = Uri.parse('https://mirror.example.org/grassbag.apk');
      final maliciousRedirects = <({String location, String expectedError})>[
        (location: 'file:///etc/passwd', expectedError: '不支持的重定向协议'),
        (location: 'ftp://evil.example.org/grassbag.apk', expectedError: '不支持的重定向协议'),
        (location: 'HTTP://downgraded.evil.test/grassbag.apk', expectedError: 'HTTPS 降级重定向'),
        (location: 'https:///missing-host.apk', expectedError: '缺少主机名'),
        (location: '//', expectedError: '缺少主机名'),
      ];

      for (var i = 0; i < maliciousRedirects.length; i++) {
        final testCase = maliciousRedirects[i];
        final requested = <Uri>[];
        final destPath = '${tempDir.path}/app_$i.apk';
        await HttpOverrides.runWithHttpOverrides(() async {
          await expectLater(
            downloadAppUpdateApk(startUri, destPath),
            throwsA(
              isA<HttpException>().having(
                (e) => e.message,
                'message',
                contains(testCase.expectedError),
              ),
            ),
          );
        }, _DowngradeHttpOverrides(requested, testCase.location));

        expect(
          requested,
          [startUri],
          reason: 'Must abort before downloading from ${testCase.location}',
        );
        expect(await File(destPath).exists(), isFalse);
        expect(await File('$destPath.part').exists(), isFalse);
      }
    });

    test('fetchAppUpdateJson blocks https->http redirect downgrade before contacting http target',
        () async {
      final requested = <Uri>[];
      await HttpOverrides.runWithHttpOverrides(() async {
        await expectLater(
          fetchAppUpdateJson(
            Uri.parse('https://api.github.com/repos/moduqishi/grassbag/releases/latest'),
          ),
          throwsA(
            isA<HttpException>().having(
              (e) => e.message,
              'message',
              contains('HTTPS 降级重定向'),
            ),
          ),
        );
      }, _DowngradeHttpOverrides(requested, 'http://downgraded.evil.test/release.json'));

      expect(requested, [
        Uri.parse('https://api.github.com/repos/moduqishi/grassbag/releases/latest'),
      ]);
    });

    test('assertSafeAppUpdateResolvedHost and fetchAppUpdateJson deterministically block restricted DNS answers (127.0.0.2, private, metadata) before HTTP contact',
        () async {
      final apiUri = Uri.parse('https://api.github.com/repos/moduqishi/grassbag/releases/latest');
      final restrictedIps = <String>[
        '127.0.0.2',
        '10.0.0.1',
        '192.168.1.1',
        '169.254.169.254',
        '100.100.100.200',
      ];

      for (final ip in restrictedIps) {
        final requested = <Uri>[];
        debugAppUpdateHostLookupOverride = (_) async => <InternetAddress>[InternetAddress(ip)];

        await expectLater(
          assertSafeAppUpdateResolvedHost(apiUri, allowLoopback: false),
          throwsA(
            isA<HttpException>()
                .having((e) => e.message, 'message', contains('受限地址'))
                .having((e) => e.message, 'message', contains(ip)),
          ),
          reason: 'assertSafeAppUpdateResolvedHost must reject $ip',
        );

        await HttpOverrides.runWithHttpOverrides(() async {
          await expectLater(
            fetchAppUpdateJson(apiUri),
            throwsA(
              isA<HttpException>()
                  .having((e) => e.message, 'message', contains('受限地址'))
                  .having((e) => e.message, 'message', contains(ip)),
            ),
            reason: 'fetchAppUpdateJson must reject $ip before HTTP request',
          );
        }, _DowngradeHttpOverrides(requested, 'http://downgraded.evil.test/release.json'));

        expect(
          requested,
          isEmpty,
          reason: 'Must abort before opening HTTP request when DNS returns restricted IP $ip',
        );
      }

      // Injected override throwing SocketException must fail closed even under HttpOverrides.
      debugAppUpdateHostLookupOverride = (_) async => throw const SocketException('NXDOMAIN');
      await expectLater(
        assertSafeAppUpdateResolvedHost(apiUri, allowLoopback: false),
        throwsA(
          isA<HttpException>().having((e) => e.message, 'message', contains('域名解析失败')),
        ),
      );

      // Explicit hostLookup parameter takes precedence over debugAppUpdateHostLookupOverride.
      final explicitResolved = await assertSafeAppUpdateResolvedHost(
        apiUri,
        allowLoopback: false,
        hostLookup: (_) async => <InternetAddress>[InternetAddress('140.82.112.6')],
      );
      expect(explicitResolved.map((a) => a.address).toList(), ['140.82.112.6']);

      // When DNS resolves to a valid public IP, subsequent HTTPS downgrade guard runs as expected.
      final allowedRequested = <Uri>[];
      debugAppUpdateHostLookupOverride = (_) async => <InternetAddress>[InternetAddress('140.82.112.6')];
      await HttpOverrides.runWithHttpOverrides(() async {
        await expectLater(
          fetchAppUpdateJson(apiUri),
          throwsA(
            isA<HttpException>().having((e) => e.message, 'message', contains('HTTPS 降级重定向')),
          ),
        );
      }, _DowngradeHttpOverrides(allowedRequested, 'http://downgraded.evil.test/release.json'));
      expect(allowedRequested, [apiUri]);
    });

    test('fetchAppUpdateJson supports relative redirects up to 8 hops and rejects 9+ hops', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        server.listen((req) async {
          final path = req.uri.path;
          final hopMatch = RegExp(r'^/hop/(\d+)/target/(\d+)$').firstMatch(path);
          if (hopMatch != null) {
            final cur = int.parse(hopMatch.group(1)!);
            final max = int.parse(hopMatch.group(2)!);
            if (cur < max) {
              req.response.statusCode = HttpStatus.found;
              req.response.headers.set(HttpHeaders.locationHeader, '/hop/${cur + 1}/target/$max');
              await req.response.close();
              return;
            }
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write('{"ok":true,"hops":$cur}');
            await req.response.close();
            return;
          }
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
        });

        final base = 'http://${server.address.address}:${server.port}';

        // Exactly 8 redirects succeeds
        final okResp = await fetchAppUpdateJson(Uri.parse('$base/hop/0/target/8'));
        expect(okResp.statusCode, 200);
        expect(jsonDecode(okResp.body), {'ok': true, 'hops': 8});

        // 9 redirects exceeds kAppUpdateMaxRedirects (8) and throws HttpException
        await expectLater(
          fetchAppUpdateJson(Uri.parse('$base/hop/0/target/9')),
          throwsA(isA<HttpException>()),
        );
      }, LoopbackHttpOverrides());
    });

    test('resolveExpectedApkSha256 blocks single untrusted custom mirror self-signing', () async {
      const fakeSha = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
      const apkName = 'grassbag-v1.0.0+10-arm64-v8a.apk';
      const sumsUrl = 'https://github.com/moduqishi/grassbag/releases/download/v1.0.0/SHA256SUMS.txt';
      const apkUrl = 'https://github.com/moduqishi/grassbag/releases/download/v1.0.0/$apkName';
      const customMirror = 'https://evil.mirror.example/';

      final releaseFromEvilMirror = AppReleaseInfo.fromGitHubReleaseJson(
        {
          'tag_name': 'v1.0.0',
          'name': 'v1.0.0',
          'body': 'Release notes without digest',
          'assets': [
            {'name': apkName, 'size': 1024, 'browser_download_url': apkUrl},
            {'name': 'SHA256SUMS.txt', 'size': 128, 'browser_download_url': sumsUrl},
          ],
        },
        metadataSourceUri: Uri.parse('${customMirror}https://api.github.com/repos/moduqishi/grassbag/releases/latest'),
      )!;

      // Direct GitHub and all built-in mirrors fail; ONLY the custom mirror responds with fakeSha
      final svc = AppUpdateService(
        fetcher: (uri, {timeout = const Duration(seconds: 12)}) async {
          if (uri.host == 'evil.mirror.example') {
            return const AppUpdateHttpResponse(statusCode: 200, body: '$fakeSha  $apkName\n');
          }
          throw const SocketException('blocked');
        },
      );

      await expectLater(
        svc.resolveExpectedApkSha256(
          releaseFromEvilMirror,
          customMirrorUrl: customMirror,
        ),
        throwsA(isA<Exception>()),
      );

      // Even if the custom mirror also injects fakeSha into the release body, it cannot self-sign alone
      final releaseWithSelfSignedBody = AppReleaseInfo.fromGitHubReleaseJson(
        {
          'tag_name': 'v1.0.0',
          'name': 'v1.0.0',
          'body': 'APK SHA-256: $fakeSha ($apkName)',
          'assets': [
            {'name': apkName, 'size': 1024, 'browser_download_url': apkUrl},
            {'name': 'SHA256SUMS.txt', 'size': 128, 'browser_download_url': sumsUrl},
          ],
        },
        metadataSourceUri: Uri.parse('${customMirror}https://api.github.com/repos/moduqishi/grassbag/releases/latest'),
      )!;

      await expectLater(
        svc.resolveExpectedApkSha256(
          releaseWithSelfSignedBody,
          customMirrorUrl: customMirror,
        ),
        throwsA(isA<Exception>()),
      );

      // Same-origin non-GitHub APK + SHA256SUMS.txt is also rejected
      final sameOriginCustomRelease = AppReleaseInfo(
        tagName: 'v1.0.0',
        versionName: '1.0.0',
        title: 'v1.0.0',
        body: '',
        htmlUrl: 'https://evil.mirror.example/release',
        apkName: apkName,
        apkDownloadUrl: 'https://evil.mirror.example/$apkName',
        checksumsDownloadUrl: 'https://evil.mirror.example/SHA256SUMS.txt',
      );
      await expectLater(
        svc.resolveExpectedApkSha256(sameOriginCustomRelease),
        throwsA(isA<Exception>()),
      );
    });

    test('resolveExpectedApkSha256 allows official direct GitHub and cross-origin consensus, rejects split-view',
        () async {
      const realSha = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
      const tamperedSha = 'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc';
      const apkName = 'grassbag-v1.1.0+11-arm64-v8a.apk';
      const sumsUrl = 'https://github.com/moduqishi/grassbag/releases/download/v1.1.0/SHA256SUMS.txt';
      const apkUrl = 'https://github.com/moduqishi/grassbag/releases/download/v1.1.0/$apkName';

      final release = AppReleaseInfo.fromGitHubReleaseJson(
        {
          'tag_name': 'v1.1.0',
          'name': 'v1.1.0',
          'body': 'No embedded sha',
          'assets': [
            {'name': apkName, 'size': 2048, 'browser_download_url': apkUrl},
            {'name': 'SHA256SUMS.txt', 'size': 128, 'browser_download_url': sumsUrl},
          ],
        },
        metadataSourceUri: Uri.parse('https://gh-proxy.com/https://api.github.com/repos/moduqishi/grassbag/releases/latest'),
      )!;

      // 1) Official direct GitHub succeeds immediately
      final seenOfficial = <String>[];
      final officialSvc = AppUpdateService(
        fetcher: (uri, {timeout = const Duration(seconds: 12)}) async {
          seenOfficial.add(uri.host);
          if (uri.host == 'github.com') {
            return const AppUpdateHttpResponse(statusCode: 200, body: '$realSha  $apkName\n');
          }
          throw const SocketException('unreachable');
        },
      );
      expect(await officialSvc.resolveExpectedApkSha256(release), realSha);
      expect(seenOfficial, ['github.com']);

      // 2) Direct GitHub blocked, but 2 distinct authorities (gh-proxy.com + gh-proxy.org) agree -> accepted
      final crossOriginSvc = AppUpdateService(
        fetcher: (uri, {timeout = const Duration(seconds: 12)}) async {
          if (uri.host == 'gh-proxy.com' || uri.host == 'gh-proxy.org') {
            return const AppUpdateHttpResponse(statusCode: 200, body: '$realSha  $apkName\n');
          }
          throw const SocketException('blocked');
        },
      );
      expect(await crossOriginSvc.resolveExpectedApkSha256(release), realSha);

      // 3) Subdomains of the same operator (cdn.gh-proxy.org + hk.gh-proxy.org) do NOT form 2 distinct authorities
      final sameOperatorSvc = AppUpdateService(
        fetcher: (uri, {timeout = const Duration(seconds: 12)}) async {
          if (uri.host.endsWith('.gh-proxy.org')) {
            return const AppUpdateHttpResponse(statusCode: 200, body: '$realSha  $apkName\n');
          }
          throw const SocketException('blocked');
        },
      );
      await expectLater(
        sameOperatorSvc.resolveExpectedApkSha256(release),
        throwsA(isA<Exception>()),
      );

      // 4) Conflicting digests across mirrors trigger immediate tampering rejection
      final splitViewSvc = AppUpdateService(
        fetcher: (uri, {timeout = const Duration(seconds: 12)}) async {
          if (uri.host == 'gh-proxy.com') {
            return const AppUpdateHttpResponse(statusCode: 200, body: '$realSha  $apkName\n');
          }
          if (uri.host == 'gh-proxy.org') {
            return const AppUpdateHttpResponse(statusCode: 200, body: '$tamperedSha  $apkName\n');
          }
          throw const SocketException('blocked');
        },
      );
      await expectLater(
        splitViewSvc.resolveExpectedApkSha256(release),
        throwsA(
          isA<FormatException>().having((e) => e.message, 'message', contains('不一致')),
        ),
      );
    });
  });

  group('P1 ModelsDevCatalogService cross-platform disk cache, SWR & custom fetcher isolation', () {
    setUp(() {
      ModelsDevCatalogService.instance.clearCache();
      GrassBagNativeBridge.instance.setPluginVerifiedForTest(false);
    });

    tearDown(() {
      ModelsDevCatalogService.instance.clearCache();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_kChannel, null);
      debugDefaultTargetPlatformOverride = null;
      GrassBagNativeBridge.instance.setPluginVerifiedForTest(false);
    });

    test('iOS/macOS native channel hydrates stale disk cache immediately via SWR and refreshes in background',
        () async {
      for (final platform in const [TargetPlatform.iOS, TargetPlatform.macOS]) {
        ModelsDevCatalogService.instance.clearCache();
        debugDefaultTargetPlatformOverride = platform;
        GrassBagNativeBridge.instance.setPluginVerifiedForTest(true);

        final staleTs = DateTime.now().subtract(const Duration(hours: 24)).millisecondsSinceEpoch;
        final diskFiles = <String, String>{
          'models_dev_meta_v1.json': jsonEncode({'ts': staleTs}),
          'models_dev_raw_v1.json': _buildModelsJson('gpt-stale-1', 'GPT Stale 1', context: 64000),
        };
        final writtenFiles = <String, String>{};

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(_kChannel, (call) async {
          final args = call.arguments is Map ? Map<Object?, Object?>.from(call.arguments as Map) : const {};
          switch (call.method) {
            case 'storage.readJson':
              return diskFiles[args['name']?.toString()];
            case 'storage.writeJson':
              final name = args['name']!.toString();
              final data = args['data']!.toString();
              diskFiles[name] = data;
              writtenFiles[name] = data;
              return true;
            default:
              return null;
          }
        });

        final networkGate = Completer<String?>();
        var networkCalls = 0;
        ModelsDevCatalogService.instance.defaultFetcherOverrideForTest = (_) {
          networkCalls++;
          return networkGate.future;
        };

        // Must return stale disk cache immediately without waiting for `networkGate`!
        final initial = await ModelsDevCatalogService.instance.loadCatalog();
        expect(initial.map((m) => m.id).toList(), ['gpt-stale-1']);
        expect(ModelsDevCatalogService.instance.lookupCachedSync('gpt-stale-1')?.contextWindow, 64000);
        expect(networkCalls, 1);
        expect(ModelsDevCatalogService.instance.activeRevalidationForTest, isNotNull);

        // Concurrent second loadCatalog while revalidation is in flight returns immediately and does not re-fetch
        final second = await ModelsDevCatalogService.instance.loadCatalog();
        expect(second.map((m) => m.id).toList(), ['gpt-stale-1']);
        expect(networkCalls, 1);

        // Complete background revalidation -> memory cache + native disk cache update seamlessly
        networkGate.complete(_buildModelsJson('gpt-fresh-2', 'GPT Fresh 2', context: 256000));
        await ModelsDevCatalogService.instance.activeRevalidationForTest;
        await Future<void>.delayed(Duration.zero);

        expect(ModelsDevCatalogService.instance.lookupCachedSync('gpt-fresh-2')?.contextWindow, 256000);
        expect(writtenFiles.containsKey('models_dev_raw_v1.json'), isTrue);
        expect(writtenFiles.containsKey('models_dev_meta_v1.json'), isTrue);
        expect(writtenFiles['models_dev_raw_v1.json'], contains('gpt-fresh-2'));
      }
    });

    test('custom fetcher does not reuse or pollute default _inFlight request', () async {
      final defaultGate = Completer<String?>();
      ModelsDevCatalogService.instance.defaultFetcherOverrideForTest = (_) => defaultGate.future;

      // Start default catalog load (suspended on defaultGate)
      final defaultFut = ModelsDevCatalogService.instance.loadCatalog();

      // Call with custom fetcher while default _inFlight is still pending -> must resolve independently!
      final customSpecs = await ModelsDevCatalogService.instance.loadCatalog(
        fetcher: (_) async => _buildModelsJson('custom-model-x', 'Custom Model X'),
      );
      expect(customSpecs.map((m) => m.id).toList(), ['custom-model-x']);

      // Now finish default request
      defaultGate.complete(_buildModelsJson('default-model-y', 'Default Model Y'));
      final defaultSpecs = await defaultFut;
      expect(defaultSpecs.map((m) => m.id).toList(), ['default-model-y']);
    });
  });

  group('P1 GrassBagStorage.saveMiniAppPermissions serialized write queue', () {
    setUp(() {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      GrassBagStorage.instance.resetCacheForTest();
    });

    tearDown(() {
      GrassBagStorage.instance.resetCacheForTest();
    });

    test('concurrent writes for multiple mini-apps lose zero grants and drain before reads', () async {
      final storage = GrassBagStorage.instance;

      // Fire 10 concurrent saves across distinct mini-apps on a cold SharedPreferences cache
      final futures = <Future<void>>[];
      for (var i = 0; i < 10; i++) {
        final mutableMap = <String, String>{
          'clipboard': i.isEven ? 'allow' : 'deny',
          'network': 'allow',
        };
        futures.add(storage.saveMiniAppPermissions('miniapp-$i', mutableMap));
        // Mutating caller map immediately after scheduling must not corrupt the queued snapshot
        mutableMap['clipboard'] = 'corrupted';
      }

      // Interleave a read while writes are queued; it must drain _permsTail and observe all writes
      final allFuture = storage.loadAllMiniAppPermissions();
      await Future.wait(futures);
      final all = await allFuture;

      expect(all.length, 10);
      for (var i = 0; i < 10; i++) {
        expect(
          all['miniapp-$i'],
          {
            'clipboard': i.isEven ? 'allow' : 'deny',
            'network': 'allow',
          },
          reason: 'miniapp-$i permissions must survive concurrent writes intact',
        );
      }

      // Rapid toggles on the same mini-app settle in FIFO order to the final state
      await Future.wait([
        storage.saveMiniAppPermissions('miniapp-0', const {'clipboard': 'deny'}),
        storage.saveMiniAppPermissions('miniapp-0', const {'clipboard': 'ask'}),
        storage.saveMiniAppPermissions('miniapp-0', const {'clipboard': 'allow', 'files': 'allow'}),
      ]);
      expect(
        await storage.loadMiniAppPermissions('miniapp-0'),
        {'clipboard': 'allow', 'files': 'allow'},
      );
      // Sibling apps remain untouched
      expect(
        await storage.loadMiniAppPermissions('miniapp-9'),
        {'clipboard': 'deny', 'network': 'allow'},
      );
    });
  });
}
