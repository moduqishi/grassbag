import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/ui_adapter/mini_app_io_io.dart';

/// Wraps a real `dart:io` [HttpClient] to assert that Mini-App transports attach
/// a pinned [connectionFactory] on the default client, while forcing `'DIRECT'`
/// proxy resolution for synthetic `.example.test` fixtures so tests stay
/// deterministic even when `http_proxy` / `https_proxy` is set in the shell.
class _PinnedConnectionSpyHttpClient implements HttpClient {
  _PinnedConnectionSpyHttpClient(this._inner);

  final HttpClient _inner;
  String Function(Uri url)? assignedFindProxy;
  MiniAppHttpConnectionFactory? assignedConnectionFactory;
  int connectionFactorySetterCalls = 0;

  @override
  set findProxy(String Function(Uri url)? f) {
    assignedFindProxy = f;
    // Keep real proxy callback observable, but force DIRECT for `.example.test`
    // fixtures so local loopback pinning is exercised end-to-end.
    _inner.findProxy = (Uri uri) {
      if (uri.host.toLowerCase().endsWith('.example.test')) {
        return 'DIRECT';
      }
      return f != null ? f(uri) : 'DIRECT';
    };
  }

  @override
  set connectionFactory(MiniAppHttpConnectionFactory? f) {
    connectionFactorySetterCalls++;
    assignedConnectionFactory = f;
    _inner.connectionFactory = f;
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
  Future<HttpClientRequest> getUrl(Uri url) => _inner.getUrl(url);

  @override
  void close({bool force = false}) => _inner.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Builds a mock [MiniAppHostResolver] that simulates a TTL=0 DNS rebinding
/// attacker: the first lookup for each host returns [firstLookupIp], while any
/// second lookup returns [rebindIp] (defaulting to cloud metadata
/// `169.254.169.254`).
MiniAppHostResolver _rebindingResolver({
  required Map<String, int> lookupCounts,
  InternetAddress? firstLookupIp,
  InternetAddress? rebindIp,
  Map<String, List<InternetAddress>>? perHostFirstLookup,
}) {
  final safeIp = firstLookupIp ?? InternetAddress.loopbackIPv4;
  final evilIp = rebindIp ?? InternetAddress('169.254.169.254');
  return (String host) async {
    final key = host.toLowerCase();
    final count = (lookupCounts[key] ?? 0) + 1;
    lookupCounts[key] = count;
    if (count == 1) {
      if (perHostFirstLookup != null && perHostFirstLookup.containsKey(key)) {
        return perHostFirstLookup[key]!;
      }
      return <InternetAddress>[safeIp];
    }
    return <InternetAddress>[evilIp];
  };
}

void main() {
  group('R38-A1 Mini-App DNS pinning (TOCTOU DNS rebinding protection)', () {
    test('miniAppHttpFetch pins resolved IP without triggering second DNS lookup', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      final seenHosts = <String>[];
      server.listen((HttpRequest req) {
        seenHosts.add(req.headers.value(HttpHeaders.hostHeader) ?? '');
        req.response
          ..statusCode = 200
          ..write('pinned-http-ok')
          ..close();
      });

      final lookupCounts = <String, int>{};
      final spy = _PinnedConnectionSpyHttpClient(HttpClient());

      final resp = await HttpOverrides.runZoned(
        () => miniAppHttpFetch(
          'http://rebind-http.example.test:${server.port}/data',
          hostResolver: _rebindingResolver(lookupCounts: lookupCounts),
        ),
        createHttpClient: (_) => spy,
      );

      expect(resp.status, 200);
      expect(resp.bodyText, 'pinned-http-ok');
      expect(lookupCounts['rebind-http.example.test'], 1);
      expect(spy.connectionFactorySetterCalls, 1);
      expect(spy.assignedConnectionFactory, isNotNull);
      expect(seenHosts, <String>['rebind-http.example.test:${server.port}']);
    });

    test('miniAppHttpFetch pins every hop across multi-hop redirects without second DNS lookup', () async {
      final server1 = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final server2 = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final server3 = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        await server1.close(force: true);
        await server2.close(force: true);
        await server3.close(force: true);
      });

      final trace = <String>[];
      server1.listen((HttpRequest req) {
        trace.add('hop1:${req.headers.value(HttpHeaders.hostHeader)}:${req.uri.path}');
        req.response
          ..statusCode = 302
          ..headers.set(
            HttpHeaders.locationHeader,
            'http://hop2.localhost:${server2.port}/step2',
          )
          ..close();
      });
      server2.listen((HttpRequest req) {
        trace.add('hop2:${req.headers.value(HttpHeaders.hostHeader)}:${req.uri.path}');
        req.response
          ..statusCode = 307
          ..headers.set(
            HttpHeaders.locationHeader,
            'http://hop3.localhost:${server3.port}/final',
          )
          ..close();
      });
      server3.listen((HttpRequest req) {
        trace.add('hop3:${req.headers.value(HttpHeaders.hostHeader)}:${req.uri.path}');
        req.response
          ..statusCode = 200
          ..write('multi-hop-pinned-ok')
          ..close();
      });

      final lookupCounts = <String, int>{};
      final spy = _PinnedConnectionSpyHttpClient(HttpClient());

      final resp = await HttpOverrides.runZoned(
        () => miniAppHttpFetch(
          'http://hop1.localhost:${server1.port}/start',
          hostResolver: _rebindingResolver(lookupCounts: lookupCounts),
        ),
        createHttpClient: (_) => spy,
      );

      expect(resp.status, 200);
      expect(resp.bodyText, 'multi-hop-pinned-ok');
      expect(lookupCounts, <String, int>{
        'hop1.localhost': 1,
        'hop2.localhost': 1,
        'hop3.localhost': 1,
      });
      expect(spy.connectionFactorySetterCalls, 1);
      expect(trace, <String>[
        'hop1:hop1.localhost:${server1.port}:/start',
        'hop2:hop2.localhost:${server2.port}:/step2',
        'hop3:hop3.localhost:${server3.port}:/final',
      ]);
    });

    test('miniAppHttpFetch blocks redirect hop when DNS rebinds to metadata or loopback', () async {
      final server1 = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final forbiddenServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        await server1.close(force: true);
        await forbiddenServer.close(force: true);
      });

      var forbiddenHit = false;
      forbiddenServer.listen((HttpRequest req) {
        forbiddenHit = true;
        req.response
          ..statusCode = 200
          ..write('should-never-reach')
          ..close();
      });
      server1.listen((HttpRequest req) {
        req.response
          ..statusCode = 302
          ..headers.set(
            HttpHeaders.locationHeader,
            'http://evil-hop.example.test:${forbiddenServer.port}/secret',
          )
          ..close();
      });

      final lookupCounts = <String, int>{};
      final spy = _PinnedConnectionSpyHttpClient(HttpClient());

      await expectLater(
        () => HttpOverrides.runZoned(
          () => miniAppHttpFetch(
            'http://safe-origin.example.test:${server1.port}/start',
            treatInitialHostAsExternalForTest: true,
            hostResolver: _rebindingResolver(
              lookupCounts: lookupCounts,
              perHostFirstLookup: <String, List<InternetAddress>>{
                'safe-origin.example.test': <InternetAddress>[
                  InternetAddress.loopbackIPv4,
                ],
                'evil-hop.example.test': <InternetAddress>[
                  InternetAddress('127.0.0.1'),
                ],
              },
            ),
          ),
          createHttpClient: (_) => spy,
        ),
        throwsA(isA<StateError>()),
      );

      expect(forbiddenHit, isFalse);
      expect(lookupCounts['safe-origin.example.test'], 1);
      expect(lookupCounts['evil-hop.example.test'], 1);
    });

    test('openStreamingRequest pins initial and multi-hop redirect IPs without second DNS lookup', () async {
      final hopServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final streamServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        await hopServer.close(force: true);
        await streamServer.close(force: true);
      });

      hopServer.listen((HttpRequest req) {
        req.response
          ..statusCode = 302
          ..headers.set(
            HttpHeaders.locationHeader,
            'http://stream-hop2.localhost:${streamServer.port}/events',
          )
          ..close();
      });
      streamServer.listen((HttpRequest req) async {
        req.response.statusCode = 200;
        req.response.headers.set(HttpHeaders.contentTypeHeader, 'text/plain; charset=utf-8');
        req.response.write('chunk-1|');
        await req.response.flush();
        req.response.write('chunk-2');
        await req.response.close();
      });

      final lookupCounts = <String, int>{};
      final spy = _PinnedConnectionSpyHttpClient(HttpClient());

      final streamResp = await HttpOverrides.runZoned(
        () => openStreamingRequest(
          'http://stream-hop1.localhost:${hopServer.port}/start',
          hostResolver: _rebindingResolver(lookupCounts: lookupCounts),
        ),
        createHttpClient: (_) => spy,
      );

      final bytes = await streamResp.collectBytes();
      expect(streamResp.status, 200);
      expect(utf8.decode(bytes), 'chunk-1|chunk-2');
      expect(lookupCounts, <String, int>{
        'stream-hop1.localhost': 1,
        'stream-hop2.localhost': 1,
      });
      expect(spy.connectionFactorySetterCalls, 1);
      expect(spy.assignedConnectionFactory, isNotNull);
    });

    test('MiniAppWebSocketHandle pins resolved IP without triggering second DNS lookup', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      final seenHosts = <String>[];
      server.listen((HttpRequest req) async {
        seenHosts.add(req.headers.value(HttpHeaders.hostHeader) ?? '');
        final ws = await WebSocketTransformer.upgrade(req);
        ws.listen((dynamic data) => ws.add('echo:$data'));
      });

      final lookupCounts = <String, int>{};
      final spy = _PinnedConnectionSpyHttpClient(HttpClient());
      final opened = Completer<void>();
      final message = Completer<Object>();
      final closed = Completer<int>();
      final errors = <String>[];

      await HttpOverrides.runZoned(
        () async {
          final handle = MiniAppWebSocketHandle.connect(
            'ws://rebind-ws.example.test:${server.port}/ws',
            connectTimeout: const Duration(seconds: 5),
            hostResolver: _rebindingResolver(lookupCounts: lookupCounts),
            onOpen: () {
              if (!opened.isCompleted) opened.complete();
            },
            onMessage: (Object data) {
              if (!message.isCompleted) message.complete(data);
            },
            onError: errors.add,
            onClose: (int code, String reason) {
              if (!closed.isCompleted) closed.complete(code);
            },
          );

          await opened.future.timeout(const Duration(seconds: 5));
          handle.send('ping');
          expect(
            await message.future.timeout(const Duration(seconds: 5)),
            'echo:ping',
          );
          handle.close(1000, 'done');
          expect(
            await closed.future.timeout(const Duration(seconds: 5)),
            1000,
          );
        },
        createHttpClient: (_) => spy,
      );

      expect(errors, isEmpty);
      expect(lookupCounts['rebind-ws.example.test'], 1);
      expect(spy.connectionFactorySetterCalls, 1);
      expect(spy.assignedConnectionFactory, isNotNull);
      expect(seenHosts, <String>['rebind-ws.example.test:${server.port}']);
    });
  });

  group('createMiniAppPinnedConnectionFactory unit guarantees', () {
    test('pins https and wss TCP to validated IP while preserving original uri.host SNI', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close());
      server.listen((Socket s) {
        unawaited(s.close());
      });

      final connectedTargets = <(InternetAddress, int)>[];
      final tlsHosts = <String>[];

      final factory = createMiniAppPinnedConnectionFactory(
        pinnedHosts: <String, List<InternetAddress>>{
          'secure.example.test': <InternetAddress>[InternetAddress.loopbackIPv4],
          'secure-ws.example.test': <InternetAddress>[InternetAddress.loopbackIPv4],
        },
        socketConnector: (InternetAddress addr, int port) {
          connectedTargets.add((addr, port));
          // Redirect port to our local echo ServerSocket so no external network
          // is touched while verifying the exact pinned IP & port arguments.
          return Socket.startConnect(addr, server.port);
        },
        tlsUpgrader: (Socket socket, {required String host}) async {
          tlsHosts.add(host);
          return socket;
        },
      );

      final httpsTask = await factory(
        Uri.parse('https://secure.example.test/api/v1'),
        null,
        null,
      );
      final httpsSock = await httpsTask.socket;
      await httpsSock.close();

      final wssTask = await factory(
        Uri.parse('wss://secure-ws.example.test/socket'),
        null,
        null,
      );
      final wssSock = await wssTask.socket;
      await wssSock.close();

      expect(connectedTargets, <(InternetAddress, int)>[
        (InternetAddress.loopbackIPv4, 443),
        (InternetAddress.loopbackIPv4, 443),
      ]);
      expect(tlsHosts, <String>['secure.example.test', 'secure-ws.example.test']);
    });

    test('fails closed on unpinned host before touching socketConnector', () async {
      var connectorCalled = false;
      final factory = createMiniAppPinnedConnectionFactory(
        pinnedHosts: <String, List<InternetAddress>>{
          'allowed.example.test': <InternetAddress>[InternetAddress('93.184.216.34')],
        },
        socketConnector: (InternetAddress addr, int port) {
          connectorCalled = true;
          return Socket.startConnect(addr, port);
        },
      );

      await expectLater(
        () => factory(Uri.parse('https://unpinned.example.test/secret'), null, null),
        throwsA(isA<SocketException>()),
      );
      expect(connectorCalled, isFalse);
    });

    test('delegates to proxySocketConnector when system proxy is active and pins when DIRECT', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close());
      server.listen((Socket s) => unawaited(s.close()));

      final proxyCalls = <(String, int)>[];
      final directCalls = <(InternetAddress, int)>[];
      var tlsCalled = false;

      final factory = createMiniAppPinnedConnectionFactory(
        pinnedHosts: <String, List<InternetAddress>>{
          'api.example.test': <InternetAddress>[InternetAddress.loopbackIPv4],
        },
        socketConnector: (InternetAddress addr, int port) {
          directCalls.add((addr, port));
          return Socket.startConnect(addr, server.port);
        },
        proxySocketConnector: (String proxyHost, int proxyPort) {
          proxyCalls.add((proxyHost, proxyPort));
          return Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
        },
        tlsUpgrader: (Socket socket, {required String host}) async {
          tlsCalled = true;
          return socket;
        },
      );

      // With proxy active: must connect to proxy without upgrading TLS directly
      // (HttpClient performs HTTP CONNECT + TLS upgrade over the proxy socket).
      final proxyTask = await factory(
        Uri.parse('https://api.example.test/v1'),
        '127.0.0.1',
        7890,
      );
      final proxySock = await proxyTask.socket;
      await proxySock.close();

      expect(proxyCalls, <(String, int)>[('127.0.0.1', 7890)]);
      expect(directCalls, isEmpty);
      expect(tlsCalled, isFalse);

      // Direct mode: must connect to pinned IP and run TLS upgrade.
      final directTask = await factory(
        Uri.parse('https://api.example.test/v1'),
        null,
        null,
      );
      final directSock = await directTask.socket;
      await directSock.close();

      expect(directCalls, <(InternetAddress, int)>[
        (InternetAddress.loopbackIPv4, 443),
      ]);
      expect(tlsCalled, isTrue);
    });

    test('falls back across multiple pinned IPs on TCP error but fails immediately on TLS error', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close());
      server.listen((Socket s) => unawaited(s.close()));

      final firstIp = InternetAddress('198.51.100.1');
      final secondIp = InternetAddress.loopbackIPv4;
      final attemptedIps = <String>[];

      final fallbackFactory = createMiniAppPinnedConnectionFactory(
        pinnedHosts: <String, List<InternetAddress>>{
          'multi.example.test': <InternetAddress>[firstIp, secondIp],
        },
        socketConnector: (InternetAddress addr, int port) async {
          attemptedIps.add(addr.address);
          if (addr == firstIp) {
            throw const SocketException('Simulated TCP connect failure');
          }
          return Socket.startConnect(addr, server.port);
        },
      );

      final task = await fallbackFactory(
        Uri.parse('http://multi.example.test/data'),
        null,
        null,
      );
      final sock = await task.socket;
      await sock.close();
      expect(attemptedIps, <String>['198.51.100.1', '127.0.0.1']);

      // TLS HandshakeException on first IP must NOT fall back to second IP.
      final tlsAttemptedIps = <String>[];
      final tlsFailFactory = createMiniAppPinnedConnectionFactory(
        pinnedHosts: <String, List<InternetAddress>>{
          'multi-tls.example.test': <InternetAddress>[firstIp, secondIp],
        },
        socketConnector: (InternetAddress addr, int port) {
          tlsAttemptedIps.add(addr.address);
          return Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
        },
        tlsUpgrader: (Socket socket, {required String host}) async {
          throw const HandshakeException('Certificate hostname mismatch');
        },
      );

      final tlsTask = await tlsFailFactory(
        Uri.parse('https://multi-tls.example.test/data'),
        null,
        null,
      );
      await expectLater(
        tlsTask.socket,
        throwsA(isA<HandshakeException>()),
      );
      expect(tlsAttemptedIps, <String>['198.51.100.1']);
    });
  });
}
