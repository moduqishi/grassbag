import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/ui_adapter/mini_app_io_io.dart';
import 'package:grassbag/ui_adapter/scripting_package_importer.dart';

void main() {
  group('validateMiniAppInitialTarget', () {
    test('always blocks link-local and cloud metadata IP literals', () {
      const blocked = <String>[
        'http://169.254.169.254/latest/meta-data/',
        'https://169.254.0.1/metadata',
        'http://[fe80::1]/meta',
        'http://[fe80::1%25eth0]/meta',
        'http://[::ffff:169.254.169.254]/latest/meta-data/',
        'http://[::ffff:a9fe:a9fe]/meta',
        'ws://169.254.169.254/ws',
        'wss://[fe80::1]/ws',
      ];
      for (final raw in blocked) {
        final uri = Uri.parse(raw);
        expect(
          () => validateMiniAppInitialTarget(targetUri: uri, blockLoopback: false),
          throwsA(isA<StateError>()),
          reason: 'Expected link-local target "$raw" to be blocked even when blockLoopback=false',
        );
        expect(
          () => validateMiniAppInitialTarget(targetUri: uri, blockLoopback: true),
          throwsA(isA<StateError>()),
          reason: 'Expected link-local target "$raw" to be blocked when blockLoopback=true',
        );
      }
    });

    test('allows loopback/localhost for normal mini-apps but blocks when blockLoopback=true', () {
      const localTargets = <String>[
        'http://localhost:3000/api',
        'http://sub.localhost:8080/api',
        'http://127.0.0.1:8080/api',
        'http://127.1.2.3/api',
        'http://[::1]:8080/api',
        'http://0.0.0.0:8000/api',
        'http://[::]:8000/api',
        'http://[::ffff:127.0.0.1]/api',
      ];
      for (final raw in localTargets) {
        final uri = Uri.parse(raw);
        expect(
          () => validateMiniAppInitialTarget(targetUri: uri, blockLoopback: false),
          returnsNormally,
          reason: 'Normal mini-app local dev target "$raw" should be allowed',
        );
        expect(
          () => validateMiniAppInitialTarget(targetUri: uri, blockLoopback: true),
          throwsA(isA<StateError>()),
          reason: 'Script import target "$raw" must block loopback/localhost',
        );
      }
    });

    test('validates resolved DNS addresses and fails closed on empty results', () {
      final uri = Uri.parse('https://api.example.com/v1');

      // Public IPs allowed
      expect(
        () => validateMiniAppInitialTarget(
          targetUri: uri,
          blockLoopback: true,
          resolvedTargetAddresses: [
            InternetAddress('93.184.216.34'),
            InternetAddress('2606:2800:220:1:248:1893:25c8:1946'),
          ],
        ),
        returnsNormally,
      );

      // Empty DNS result rejected fail-closed
      expect(
        () => validateMiniAppInitialTarget(
          targetUri: uri,
          blockLoopback: false,
          resolvedTargetAddresses: const [],
        ),
        throwsA(isA<StateError>()),
      );

      // Link-local DNS resolution always blocked
      for (final ip in ['169.254.169.254', 'fe80::1', '::ffff:169.254.169.254']) {
        expect(
          () => validateMiniAppInitialTarget(
            targetUri: uri,
            blockLoopback: false,
            resolvedTargetAddresses: [InternetAddress(ip)],
          ),
          throwsA(isA<StateError>()),
          reason: 'Expected DNS resolution to $ip to be blocked',
        );
      }

      // Loopback DNS resolution allowed for normal mini-apps, blocked for scriptImport
      expect(
        () => validateMiniAppInitialTarget(
          targetUri: uri,
          blockLoopback: false,
          resolvedTargetAddresses: [InternetAddress('127.0.0.1')],
        ),
        returnsNormally,
      );
      expect(
        () => validateMiniAppInitialTarget(
          targetUri: uri,
          blockLoopback: true,
          resolvedTargetAddresses: [InternetAddress('127.0.0.1')],
        ),
        throwsA(isA<StateError>()),
      );
    });
  });

  group('miniAppHttpFetch initial SSRF & DNS fail-closed', () {
    test('blocks initial link-local IP literals before opening any connection', () async {
      for (final url in <String>[
        'http://169.254.169.254/latest/meta-data/',
        'http://[fe80::1]/meta',
        'http://[::ffff:169.254.169.254]/meta',
      ]) {
        await expectLater(
          () => miniAppHttpFetch(url),
          throwsA(isA<StateError>()),
          reason: 'Expected initial HTTP fetch to "$url" to be blocked',
        );
      }
    });

    test('blocks initial domain resolving to link-local and fails closed on DNS errors', () async {
      await expectLater(
        () => miniAppHttpFetch(
          'http://metadata.example.invalid/latest',
          hostResolver: (_) async => [InternetAddress('169.254.169.254')],
        ),
        throwsA(isA<StateError>()),
      );

      await expectLater(
        () => miniAppHttpFetch(
          'http://v6meta.example.invalid/latest',
          hostResolver: (_) async => [InternetAddress('fe80::1')],
        ),
        throwsA(isA<StateError>()),
      );

      await expectLater(
        () => miniAppHttpFetch(
          'http://dns-error.example.invalid/',
          hostResolver: (_) async => throw const SocketException('NXDOMAIN'),
        ),
        throwsA(isA<StateError>()),
      );

      await expectLater(
        () => miniAppHttpFetch(
          'http://dns-empty.example.invalid/',
          hostResolver: (_) async => const [],
        ),
        throwsA(isA<StateError>()),
      );
    });

    test('scriptImport=true blocks localhost, loopback literals, and DNS resolving to loopback', () async {
      for (final url in <String>[
        'https://localhost/script.tsx',
        'https://api.localhost/script.tsx',
        'https://127.0.0.1/script.tsx',
        'https://[::1]/script.tsx',
        'https://169.254.169.254/script.tsx',
      ]) {
        await expectLater(
          () => miniAppHttpFetch(url, scriptImport: true),
          throwsA(isA<StateError>()),
          reason: 'Expected scriptImport fetch to "$url" to be blocked',
        );
      }

      await expectLater(
        () => miniAppHttpFetch(
          'https://rebind.example.invalid/script.tsx',
          scriptImport: true,
          hostResolver: (_) async => [InternetAddress('127.0.0.1')],
        ),
        throwsA(isA<StateError>()),
      );
    });

    test('allows normal mini-app local dev HTTP request and fails closed on redirect DNS errors', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) {
        if (req.uri.path == '/ok') {
          req.response
            ..statusCode = 200
            ..write('local-ok')
            ..close();
        } else if (req.uri.path == '/redir-local') {
          req.response
            ..statusCode = 302
            ..headers.set(HttpHeaders.locationHeader, '/ok')
            ..close();
        } else if (req.uri.path == '/redir-dns-fail') {
          req.response
            ..statusCode = 302
            ..headers.set(HttpHeaders.locationHeader, 'http://unresolvable.example.invalid/target')
            ..close();
        } else if (req.uri.path == '/redir-dns-empty') {
          req.response
            ..statusCode = 302
            ..headers.set(HttpHeaders.locationHeader, 'http://empty.example.invalid/target')
            ..close();
        } else if (req.uri.path == '/redir-dns-meta') {
          req.response
            ..statusCode = 302
            ..headers.set(HttpHeaders.locationHeader, 'http://meta-rebind.example.invalid/target')
            ..close();
        } else if (req.uri.path == '/redir-dns-loopback') {
          req.response
            ..statusCode = 302
            ..headers.set(HttpHeaders.locationHeader, 'http://loopback-rebind.example.invalid/target')
            ..close();
        } else {
          req.response
            ..statusCode = 404
            ..close();
        }
      });

      // Normal mini-app direct loopback request succeeds
      final direct = await miniAppHttpFetch('http://127.0.0.1:${server.port}/ok');
      expect(direct.status, 200);
      expect(direct.bodyText, 'local-ok');

      // Normal mini-app local redirect succeeds
      final localRedir = await miniAppHttpFetch('http://127.0.0.1:${server.port}/redir-local');
      expect(localRedir.status, 200);
      expect(localRedir.bodyText, 'local-ok');

      // Redirect DNS lookup failure must fail-closed (never continue with resolved=null)
      await expectLater(
        () => miniAppHttpFetch(
          'http://127.0.0.1:${server.port}/redir-dns-fail',
          hostResolver: (_) async => throw const SocketException('Temporary failure in name resolution'),
        ),
        throwsA(isA<StateError>()),
      );

      // Redirect DNS empty result must fail-closed
      await expectLater(
        () => miniAppHttpFetch(
          'http://127.0.0.1:${server.port}/redir-dns-empty',
          hostResolver: (_) async => const [],
        ),
        throwsA(isA<StateError>()),
      );

      // Redirect DNS resolving to link-local metadata must be blocked
      await expectLater(
        () => miniAppHttpFetch(
          'http://127.0.0.1:${server.port}/redir-dns-meta',
          hostResolver: (_) async => [InternetAddress('169.254.169.254')],
        ),
        throwsA(isA<StateError>()),
      );

      // External request redirecting to domain resolving to loopback must be blocked
      await expectLater(
        () => miniAppHttpFetch(
          'http://127.0.0.1:${server.port}/redir-dns-loopback',
          treatInitialHostAsExternalForTest: true,
          hostResolver: (_) async => [InternetAddress('127.0.0.1')],
        ),
        throwsA(isA<StateError>()),
      );
    });
  });

  group('MiniAppWebSocketHandle SSRF & DNS fail-closed', () {
    Future<({String? error, int closeCode, String closeReason})> expectWsBlocked(
      String url, {
      MiniAppHostResolver? hostResolver,
    }) async {
      final errorCompleter = Completer<String?>();
      final closeCompleter = Completer<(int, String)>();
      var opened = false;

      MiniAppWebSocketHandle.connect(
        url,
        hostResolver: hostResolver,
        onOpen: () => opened = true,
        onError: (err) {
          if (!errorCompleter.isCompleted) errorCompleter.complete(err);
        },
        onClose: (code, reason) {
          if (!closeCompleter.isCompleted) closeCompleter.complete((code, reason));
        },
      );

      final (code, reason) = await closeCompleter.future.timeout(const Duration(seconds: 5));
      final err = errorCompleter.isCompleted ? await errorCompleter.future : null;
      expect(opened, isFalse, reason: 'Blocked WebSocket "$url" must never open');
      return (error: err, closeCode: code, closeReason: reason);
    }

    test('blocks link-local/metadata literals, empty host, DNS link-local, and DNS failures', () async {
      for (final url in <String>[
        'ws:///missing-host',
        'http://127.0.0.1:8080/not-ws',
        'ws://169.254.169.254/latest/meta-data/',
        'wss://[fe80::1]/ws',
        'ws://[::ffff:169.254.169.254]/ws',
      ]) {
        final res = await expectWsBlocked(url);
        expect(res.closeCode, 1006);
        expect(res.error, isNotNull);
      }

      final dnsMeta = await expectWsBlocked(
        'ws://meta.example.invalid/ws',
        hostResolver: (_) async => [InternetAddress('169.254.169.254')],
      );
      expect(dnsMeta.closeCode, 1006);
      expect(dnsMeta.error, contains('安全策略拦截'));

      final dnsFail = await expectWsBlocked(
        'ws://dnsfail.example.invalid/ws',
        hostResolver: (_) async => throw const SocketException('NXDOMAIN'),
      );
      expect(dnsFail.closeCode, 1006);
      expect(dnsFail.error, contains('fail-closed'));

      final dnsEmpty = await expectWsBlocked(
        'ws://dnsempty.example.invalid/ws',
        hostResolver: (_) async => const [],
      );
      expect(dnsEmpty.closeCode, 1006);
      expect(dnsEmpty.error, contains('fail-closed'));
    });

    test('allows legitimate local dev WebSocket connection on 127.0.0.1', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        final ws = await WebSocketTransformer.upgrade(req);
        ws.listen((data) {
          ws.add('echo:$data');
        });
      });

      final openCompleter = Completer<void>();
      final messageCompleter = Completer<Object>();
      final closeCompleter = Completer<int>();

      final handle = MiniAppWebSocketHandle.connect(
        'ws://127.0.0.1:${server.port}/ws',
        onOpen: () {
          if (!openCompleter.isCompleted) openCompleter.complete();
        },
        onMessage: (data) {
          if (!messageCompleter.isCompleted) messageCompleter.complete(data);
        },
        onClose: (code, _) {
          if (!closeCompleter.isCompleted) closeCompleter.complete(code);
        },
      );

      await openCompleter.future.timeout(const Duration(seconds: 5));
      handle.send('ping');
      final echoed = await messageCompleter.future.timeout(const Duration(seconds: 5));
      expect(echoed, 'echo:ping');

      handle.close(1000, 'done');
      await closeCompleter.future.timeout(const Duration(seconds: 5));
    });
  });

  group('ScriptingPackageImporter.acceptsDownload SSRF guard', () {
    test('rejects localhost, loopback, unspecified, and link-local hosts', () {
      const blocked = <String>[
        'https://localhost/script.tsx',
        'https://LOCALHOST./script.tsx',
        'https://sub.localhost/script.tsx',
        'https://127.0.0.1/script.tsx',
        'https://127.0.0.1:8443/script.tsx',
        'https://127.1.2.3/script.tsx',
        'https://0.0.0.0/script.tsx',
        'https://169.254.169.254/latest/meta-data/',
        'https://[::1]/script.tsx',
        'https://[::]/script.tsx',
        'https://[fe80::1]/script.tsx',
        'https://[fe80::1%25en0]/script.tsx',
        'https://[::ffff:127.0.0.1]/script.tsx',
        'https://[::ffff:169.254.169.254]/script.tsx',
      ];
      for (final url in blocked) {
        expect(
          ScriptingPackageImporter.acceptsDownload(url),
          isFalse,
          reason: 'Expected acceptsDownload("$url") to be false',
        );
      }
    });

    test('accepts legitimate public HTTPS remote script URLs', () {
      const allowed = <String>[
        'https://raw.githubusercontent.com/moduqishi/grassbag/main/demo/index.tsx',
        'https://github.com/moduqishi/grassbag',
        'https://scripting.fun/bundles/demo.scripting',
        'https://93.184.216.34/demo.scripting',
        'https://[2606:2800:220:1:248:1893:25c8:1946]/demo.scripting',
      ];
      for (final url in allowed) {
        expect(
          ScriptingPackageImporter.acceptsDownload(url),
          isTrue,
          reason: 'Expected acceptsDownload("$url") to be true',
        );
      }
    });

    test('importFromUrl rejects localhost and metadata URLs before network access', () async {
      final resLocal = await ScriptingPackageImporter.importFromUrl('https://127.0.0.1/app.scripting');
      expect(resLocal.ok, isFalse);

      final resMeta = await ScriptingPackageImporter.importFromUrl('https://169.254.169.254/latest/meta-data/');
      expect(resMeta.ok, isFalse);
    });
  });

  group('resolveMiniAppProxyForUri & HTTP proxy hardening', () {
    const proxyEnv = <String, String>{
      'http_proxy': 'http://proxy.example.invalid:8080',
      'https_proxy': 'http://secure-proxy.example.invalid:8443',
      'HTTP_PROXY': 'http://proxy.example.invalid:8080',
      'HTTPS_PROXY': 'http://secure-proxy.example.invalid:8443',
    };

    test('forces DIRECT for loopback hosts (127/8, localhost, *.localhost, ::1, IPv4-mapped IPv6)', () {
      const loopbackUris = <String>[
        'http://127.0.0.1:8080/api',
        'https://127.0.0.1:8443/api',
        'http://127.0.0.2/api',
        'http://127.255.255.254:9000/api',
        'http://localhost:3000/api',
        'https://LOCALHOST.:3000/api',
        'http://sub.localhost:8080/api',
        'https://a.b.LOCALHOST./api',
        'http://[::1]:8080/api',
        'https://[0:0:0:0:0:0:0:1]:8443/api',
        'http://[::1%25lo0]:8080/api',
        'http://[::ffff:127.0.0.1]:8080/api',
        'https://[::ffff:127.1.2.3]:8443/api',
        'http://[::ffff:7f00:1]:8080/api',
        'http://[::ffff:7f00:0001]:8080/api',
        'http://[0:0:0:0:0:ffff:127.0.0.1]:8080/api',
        'ws://127.0.0.1:8080/ws',
        'wss://localhost:8443/ws',
        'ws://[::1]:8080/ws',
        'ws://[::ffff:7f00:1]:8080/ws',
      ];

      for (final raw in loopbackUris) {
        final uri = Uri.parse(raw);
        expect(
          resolveMiniAppProxyForUri(uri, environment: proxyEnv),
          'DIRECT',
          reason: 'Loopback URI "$raw" must bypass proxy and return DIRECT',
        );
      }
    });

    test('falls back to HttpClient.findProxyFromEnvironment for non-loopback hosts', () {
      const nonLoopbackHttpUris = <String>[
        'http://api.example.com/v1',
        'http://notlocalhost/v1',
        'http://localhost.example.com/v1',
        'http://128.0.0.1/v1',
        'http://10.0.0.1/v1',
        'http://93.184.216.34/v1',
        'http://[2606:2800:220:1:248:1893:25c8:1946]/v1',
        'http://[::ffff:128.0.0.1]/v1',
        'http://[::ffff:93.184.216.34]/v1',
      ];

      for (final raw in nonLoopbackHttpUris) {
        final uri = Uri.parse(raw);
        expect(
          resolveMiniAppProxyForUri(uri, environment: proxyEnv),
          HttpClient.findProxyFromEnvironment(uri, environment: proxyEnv),
          reason: 'Non-loopback HTTP URI "$raw" must delegate to findProxyFromEnvironment',
        );
        expect(
          resolveMiniAppProxyForUri(uri, environment: proxyEnv),
          contains('PROXY proxy.example.invalid:8080'),
        );
      }

      final httpsUri = Uri.parse('https://api.example.com/v1');
      expect(
        resolveMiniAppProxyForUri(httpsUri, environment: proxyEnv),
        HttpClient.findProxyFromEnvironment(httpsUri, environment: proxyEnv),
      );
      expect(
        resolveMiniAppProxyForUri(httpsUri, environment: proxyEnv),
        contains('PROXY secure-proxy.example.invalid:8443'),
      );

      // Respects no_proxy from environment for non-loopback hosts.
      final noProxyEnv = <String, String>{
        ...proxyEnv,
        'no_proxy': 'api.example.com',
      };
      expect(
        resolveMiniAppProxyForUri(httpsUri, environment: noProxyEnv),
        'DIRECT',
      );
      expect(
        resolveMiniAppProxyForUri(httpsUri, environment: const <String, String>{}),
        'DIRECT',
      );
    });

    test('miniAppHttpFetch mounts resolveMiniAppProxyForUri by default and preserves custom httpClientFactory', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) {
        req.response
          ..statusCode = 200
          ..write('proxy-ok')
          ..close();
      });

      // 1. Default HttpClient (no httpClientFactory) gets resolveMiniAppProxyForUri.
      final defaultSpy = _ProxySpyHttpClient(HttpClient());
      final defaultResp = await HttpOverrides.runZoned(
        () => miniAppHttpFetch('http://127.0.0.1:${server.port}/default'),
        createHttpClient: (_) => defaultSpy,
      );
      expect(defaultResp.status, 200);
      expect(defaultResp.bodyText, 'proxy-ok');
      expect(defaultSpy.findProxySetterCalls, 1);
      expect(identical(defaultSpy.assignedFindProxy, resolveMiniAppProxyForUri), isTrue);

      // 2. External httpClientFactory must NOT have its findProxy silently overwritten.
      final seenUris = <Uri>[];
      String customFindProxy(Uri uri) {
        seenUris.add(uri);
        return 'DIRECT';
      }

      final customSpy = _ProxySpyHttpClient(HttpClient())..findProxy = customFindProxy;
      expect(customSpy.findProxySetterCalls, 1);

      final customResp = await miniAppHttpFetch(
        'http://127.0.0.1:${server.port}/custom',
        httpClientFactory: () => customSpy,
      );
      expect(customResp.status, 200);
      expect(customResp.bodyText, 'proxy-ok');
      expect(customSpy.findProxySetterCalls, 1);
      expect(identical(customSpy.assignedFindProxy, customFindProxy), isTrue);
      expect(seenUris, isNotEmpty);
      expect(seenUris.first.host, '127.0.0.1');
    });
  });
}

class _ProxySpyHttpClient implements HttpClient {
  _ProxySpyHttpClient(this._inner);

  final HttpClient _inner;
  String Function(Uri url)? assignedFindProxy;
  int findProxySetterCalls = 0;

  @override
  set findProxy(String Function(Uri url)? f) {
    findProxySetterCalls++;
    assignedFindProxy = f;
    _inner.findProxy = f;
  }

  @override
  Duration? get connectionTimeout => _inner.connectionTimeout;

  @override
  set connectionTimeout(Duration? value) {
    _inner.connectionTimeout = value;
  }

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) =>
      _inner.openUrl(method, url);

  @override
  void close({bool force = false}) => _inner.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
