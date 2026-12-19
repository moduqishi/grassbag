import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/ui_adapter/mini_app_io_io.dart';

void main() {
  group('MiniAppWebSocketHandle handshake timeout & early-close hardening', () {
    test('normal handshake succeeds and exchanges messages with per-connection HttpClient', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((HttpRequest req) async {
        if (WebSocketTransformer.isUpgradeRequest(req)) {
          final ws = await WebSocketTransformer.upgrade(req);
          ws.listen((dynamic data) {
            ws.add('echo:$data');
          });
        } else {
          req.response
            ..statusCode = 404
            ..close();
        }
      });

      final opened = Completer<void>();
      final message = Completer<Object>();
      final closed = Completer<int>();
      final errors = <String>[];

      final handle = MiniAppWebSocketHandle.connect(
        'ws://127.0.0.1:${server.port}/ws',
        connectTimeout: const Duration(seconds: 5),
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
      expect(handle.readyState, 1);

      handle.send('ping');
      expect(await message.future.timeout(const Duration(seconds: 5)), 'echo:ping');

      handle.close(1000, 'done');
      expect(await closed.future.timeout(const Duration(seconds: 5)), 1000);
      expect(handle.readyState, 3);
      expect(errors, isEmpty);
    });

    test('slow handshake timeout aborts underlying TCP socket without leaking', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close());

      final accepted = Completer<Socket>();
      final serverSawClientDisconnect = Completer<void>();

      server.listen((Socket clientSock) {
        if (!accepted.isCompleted) accepted.complete(clientSock);
        // Intentionally never send an HTTP 101 response; wait for client to abort.
        clientSock.listen(
          (_) {},
          onDone: () {
            if (!serverSawClientDisconnect.isCompleted) {
              serverSawClientDisconnect.complete();
            }
            unawaited(clientSock.close());
          },
          onError: (_) {
            if (!serverSawClientDisconnect.isCompleted) {
              serverSawClientDisconnect.complete();
            }
          },
        );
      });

      var openCalled = false;
      final errorCompleter = Completer<String>();
      final closeCompleter = Completer<int>();

      final handle = MiniAppWebSocketHandle.connect(
        'ws://127.0.0.1:${server.port}/stalled',
        connectTimeout: const Duration(milliseconds: 180),
        onOpen: () => openCalled = true,
        onError: (String err) {
          if (!errorCompleter.isCompleted) errorCompleter.complete(err);
        },
        onClose: (int code, String reason) {
          if (!closeCompleter.isCompleted) closeCompleter.complete(code);
        },
      );

      await accepted.future.timeout(const Duration(seconds: 3));
      final err = await errorCompleter.future.timeout(const Duration(seconds: 3));
      final code = await closeCompleter.future.timeout(const Duration(seconds: 3));

      expect(openCalled, isFalse);
      expect(err, contains('TimeoutException'));
      expect(code, 1006);
      expect(handle.readyState, 3);

      // The server socket must observe client disconnect promptly because
      // client.close(force: true) was called on timeout.
      await serverSawClientDisconnect.future.timeout(const Duration(seconds: 3));
    });

    test('early close() during handshake aborts HttpClient and closes TCP socket', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close());

      final accepted = Completer<Socket>();
      final serverSawClientDisconnect = Completer<void>();

      server.listen((Socket clientSock) {
        if (!accepted.isCompleted) accepted.complete(clientSock);
        clientSock.listen(
          (_) {},
          onDone: () {
            if (!serverSawClientDisconnect.isCompleted) {
              serverSawClientDisconnect.complete();
            }
            unawaited(clientSock.close());
          },
          onError: (_) {
            if (!serverSawClientDisconnect.isCompleted) {
              serverSawClientDisconnect.complete();
            }
          },
        );
      });

      var openCalled = false;
      final errors = <String>[];
      final closeCompleter = Completer<(int, String)>();

      final handle = MiniAppWebSocketHandle.connect(
        'ws://127.0.0.1:${server.port}/stalled-close',
        connectTimeout: const Duration(seconds: 10),
        onOpen: () => openCalled = true,
        onError: errors.add,
        onClose: (int code, String reason) {
          if (!closeCompleter.isCompleted) closeCompleter.complete((code, reason));
        },
      );

      await accepted.future.timeout(const Duration(seconds: 3));
      handle.close(1000, 'user_cancel');

      final (code, reason) = await closeCompleter.future.timeout(const Duration(seconds: 3));
      expect(code, 1000);
      expect(reason, 'user_cancel');
      expect(handle.readyState, 3);

      // Underlying TCP connection must be forcefully aborted immediately.
      await serverSawClientDisconnect.future.timeout(const Duration(seconds: 3));
      // Allow any trailing microtasks from aborted handshake to settle.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(openCalled, isFalse);
      expect(errors, isEmpty);
    });

    test('late-completing WebSocket after timeout is immediately closed without leaking', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      final serverWsClosed = Completer<void>();
      server.listen((HttpRequest req) async {
        final ws = await WebSocketTransformer.upgrade(req);
        ws.listen(
          (_) {},
          onDone: () {
            if (!serverWsClosed.isCompleted) serverWsClosed.complete();
          },
        );
      });

      final delayedConnector = Completer<WebSocket>();
      var openCalled = false;
      final closeCompleter = Completer<int>();

      final handle = MiniAppWebSocketHandle.connect(
        'ws://127.0.0.1:${server.port}/late-timeout',
        connectTimeout: const Duration(milliseconds: 80),
        webSocketConnector: (
          String url, {
          Iterable<String>? protocols,
          HttpClient? customClient,
        }) {
          expect(customClient, isNotNull);
          return delayedConnector.future;
        },
        onOpen: () => openCalled = true,
        onClose: (int code, String reason) {
          if (!closeCompleter.isCompleted) closeCompleter.complete(code);
        },
      );

      // Wait for timeout to fire first.
      expect(await closeCompleter.future.timeout(const Duration(seconds: 3)), 1006);
      expect(handle.readyState, 3);

      // Now simulate the underlying connectFuture completing late with a real WebSocket.
      final realWs = await WebSocket.connect('ws://127.0.0.1:${server.port}/late-timeout');
      delayedConnector.complete(realWs);

      // The late-completion callback must immediately close `realWs`.
      await serverWsClosed.future.timeout(const Duration(seconds: 3));
      expect(openCalled, isFalse);
      expect(handle.readyState, 3);
    });

    test('late-completing WebSocket after early close() is immediately closed', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      final serverWsClosed = Completer<int?>();
      server.listen((HttpRequest req) async {
        final ws = await WebSocketTransformer.upgrade(req);
        ws.listen(
          (_) {},
          onDone: () {
            if (!serverWsClosed.isCompleted) serverWsClosed.complete(ws.closeCode);
          },
        );
      });

      final delayedConnector = Completer<WebSocket>();
      final connectorStarted = Completer<void>();
      var openCalled = false;
      final errors = <String>[];
      final closeCompleter = Completer<int>();

      final handle = MiniAppWebSocketHandle.connect(
        'ws://127.0.0.1:${server.port}/late-close',
        connectTimeout: const Duration(seconds: 10),
        webSocketConnector: (
          String url, {
          Iterable<String>? protocols,
          HttpClient? customClient,
        }) {
          if (!connectorStarted.isCompleted) connectorStarted.complete();
          return delayedConnector.future;
        },
        onOpen: () => openCalled = true,
        onError: errors.add,
        onClose: (int code, String reason) {
          if (!closeCompleter.isCompleted) closeCompleter.complete(code);
        },
      );

      await connectorStarted.future.timeout(const Duration(seconds: 3));
      handle.close(1001, 'going_away');
      expect(await closeCompleter.future.timeout(const Duration(seconds: 3)), 1001);

      // Complete connector after close() has already been called.
      final realWs = await WebSocket.connect('ws://127.0.0.1:${server.port}/late-close');
      delayedConnector.complete(realWs);

      final serverCode = await serverWsClosed.future.timeout(const Duration(seconds: 3));
      expect(serverCode, 1001);
      expect(openCalled, isFalse);
      expect(errors, isEmpty);
      expect(handle.readyState, 3);
    });

    test('default WebSocket HttpClient mounts resolveMiniAppProxyForUri for loopback bypass', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((HttpRequest req) async {
        final ws = await WebSocketTransformer.upgrade(req);
        ws.listen((dynamic data) => ws.add('ws:$data'));
      });

      final spy = _WsProxySpyHttpClient(HttpClient());
      final capturedClient = Completer<HttpClient?>();
      final opened = Completer<void>();
      final message = Completer<Object>();
      final closed = Completer<int>();

      await HttpOverrides.runZoned(
        () async {
          final handle = MiniAppWebSocketHandle.connect(
            'ws://127.0.0.1:${server.port}/proxy-default',
            connectTimeout: const Duration(seconds: 5),
            webSocketConnector: (
              String url, {
              Iterable<String>? protocols,
              HttpClient? customClient,
            }) {
              if (!capturedClient.isCompleted) {
                capturedClient.complete(customClient);
              }
              return WebSocket.connect(
                url,
                protocols: protocols,
                customClient: customClient,
              );
            },
            onOpen: () {
              if (!opened.isCompleted) opened.complete();
            },
            onMessage: (Object data) {
              if (!message.isCompleted) message.complete(data);
            },
            onClose: (int code, String reason) {
              if (!closed.isCompleted) closed.complete(code);
            },
          );

          await opened.future.timeout(const Duration(seconds: 5));
          final usedClient = await capturedClient.future.timeout(const Duration(seconds: 5));
          expect(identical(usedClient, spy), isTrue);
          expect(spy.findProxySetterCalls, 1);
          expect(identical(spy.assignedFindProxy, resolveMiniAppProxyForUri), isTrue);

          handle.send('hi');
          expect(await message.future.timeout(const Duration(seconds: 5)), 'ws:hi');
          handle.close(1000, 'done');
          expect(await closed.future.timeout(const Duration(seconds: 5)), 1000);
        },
        createHttpClient: (_) => spy,
      );
    });

    test('external httpClientFactory custom findProxy is never overwritten by MiniAppWebSocketHandle', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((HttpRequest req) async {
        final ws = await WebSocketTransformer.upgrade(req);
        ws.listen((dynamic data) => ws.add('custom:$data'));
      });

      final seenUris = <Uri>[];
      String callerFindProxy(Uri uri) {
        seenUris.add(uri);
        return 'DIRECT';
      }

      final customClient = _WsProxySpyHttpClient(HttpClient())
        ..findProxy = callerFindProxy;
      expect(customClient.findProxySetterCalls, 1);

      final opened = Completer<void>();
      final message = Completer<Object>();
      final closed = Completer<int>();
      final errors = <String>[];

      final handle = MiniAppWebSocketHandle.connect(
        'ws://127.0.0.1:${server.port}/proxy-custom',
        connectTimeout: const Duration(seconds: 5),
        httpClientFactory: () => customClient,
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
      expect(customClient.findProxySetterCalls, 1);
      expect(identical(customClient.assignedFindProxy, callerFindProxy), isTrue);
      expect(seenUris, isNotEmpty);
      expect(seenUris.first.host, '127.0.0.1');

      handle.send('ok');
      expect(await message.future.timeout(const Duration(seconds: 5)), 'custom:ok');
      handle.close(1000, 'done');
      expect(await closed.future.timeout(const Duration(seconds: 5)), 1000);
      expect(errors, isEmpty);
    });

    test('resolveMiniAppProxyForUri isolates loopback and IPv4-mapped IPv6 loopback from system proxy', () {
      const env = <String, String>{
        'http_proxy': 'http://127.0.0.1:7890',
        'https_proxy': 'http://127.0.0.1:7890',
      };

      expect(
        resolveMiniAppProxyForUri(Uri.parse('ws://127.0.0.1:8080/ws'), environment: env),
        'DIRECT',
      );
      expect(
        resolveMiniAppProxyForUri(Uri.parse('wss://localhost:8443/ws'), environment: env),
        'DIRECT',
      );
      expect(
        resolveMiniAppProxyForUri(Uri.parse('ws://dev.localhost:8080/ws'), environment: env),
        'DIRECT',
      );
      expect(
        resolveMiniAppProxyForUri(Uri.parse('ws://[::1]:8080/ws'), environment: env),
        'DIRECT',
      );
      expect(
        resolveMiniAppProxyForUri(Uri.parse('ws://[::ffff:127.0.0.1]:8080/ws'), environment: env),
        'DIRECT',
      );
      expect(
        resolveMiniAppProxyForUri(Uri.parse('ws://[::ffff:7f00:1]:8080/ws'), environment: env),
        'DIRECT',
      );

      final externalHttp = Uri.parse('http://example.com/ws');
      expect(
        resolveMiniAppProxyForUri(externalHttp, environment: env),
        HttpClient.findProxyFromEnvironment(externalHttp, environment: env),
      );
      expect(
        resolveMiniAppProxyForUri(externalHttp, environment: env),
        contains('PROXY 127.0.0.1:7890'),
      );
    });
  });

  group('MiniAppFileSandbox same-path moveFile / moveFileSync & root protection', () {
    late MiniAppFileSandbox sandbox;

    setUp(() {
      sandbox = MiniAppFileSandbox(
        'r18_a2_hardening_${DateTime.now().microsecondsSinceEpoch}',
      );
    });

    tearDown(() async {
      await sandbox.purgeSandbox();
    });

    test('moveFile and moveFileSync preserve file contents when src and dst refer to same path', () async {
      await sandbox.writeAsString('Documents/note.txt', 'important-payload');

      // Exact same relative path
      await sandbox.moveFile('Documents/note.txt', 'Documents/note.txt');
      expect(await sandbox.exists('Documents/note.txt'), isTrue);
      expect(await sandbox.readAsString('Documents/note.txt'), 'important-payload');

      // Sync exact same path
      sandbox.moveFileSync('Documents/note.txt', 'Documents/note.txt');
      expect(sandbox.existsSync('Documents/note.txt'), isTrue);
      expect(sandbox.readAsStringSync('Documents/note.txt'), 'important-payload');

      // Relative vs absolute + dot-segments + trailing slash
      await sandbox.moveFile(
        'Documents/note.txt',
        '${sandbox.documentsPath}/./sub/../note.txt/',
      );
      expect(await sandbox.readAsString('Documents/note.txt'), 'important-payload');

      sandbox.moveFileSync(
        '${sandbox.documentsPath}/note.txt/',
        'Documents/./note.txt',
      );
      expect(sandbox.readAsStringSync('Documents/note.txt'), 'important-payload');
    });

    test('moveFile and moveFileSync preserve file contents across in-sandbox symlinks', () async {
      await sandbox.createDirectory('Documents/real_dir');
      await sandbox.writeAsString('Documents/real_dir/data.txt', 'symlink-safe-data');

      // Create an in-sandbox directory symlink and file symlink
      final dirLink = Link('${sandbox.documentsPath}/link_dir');
      final fileLink = Link('${sandbox.documentsPath}/link_data.txt');
      try {
        dirLink.createSync('${sandbox.documentsPath}/real_dir');
        fileLink.createSync('${sandbox.documentsPath}/real_dir/data.txt');
      } on FileSystemException {
        // Symlink creation may require elevated privileges on some Windows setups.
        return;
      }

      await sandbox.moveFile('Documents/real_dir/data.txt', 'Documents/link_dir/data.txt');
      expect(await sandbox.readAsString('Documents/real_dir/data.txt'), 'symlink-safe-data');

      sandbox.moveFileSync('Documents/link_dir/data.txt', 'Documents/real_dir/data.txt');
      expect(sandbox.readAsStringSync('Documents/real_dir/data.txt'), 'symlink-safe-data');

      await sandbox.moveFile('Documents/real_dir/data.txt', 'Documents/link_data.txt');
      expect(await sandbox.readAsString('Documents/real_dir/data.txt'), 'symlink-safe-data');
    });

    test('moveFile and moveFileSync preserve file contents on case-insensitive same-path alias', () async {
      await sandbox.writeAsString('Documents/MixedCase.txt', 'case-payload');
      final isCaseInsensitiveFs = File('${sandbox.documentsPath}/mixedcase.txt').existsSync();

      if (isCaseInsensitiveFs) {
        await sandbox.moveFile('Documents/MixedCase.txt', 'Documents/mixedcase.txt');
        expect(await sandbox.exists('Documents/MixedCase.txt'), isTrue);
        expect(await sandbox.readAsString('Documents/MixedCase.txt'), 'case-payload');

        sandbox.moveFileSync('Documents/mixedcase.txt', 'Documents/MIXEDCASE.TXT');
        expect(sandbox.existsSync('Documents/MixedCase.txt'), isTrue);
        expect(sandbox.readAsStringSync('Documents/MixedCase.txt'), 'case-payload');
      } else {
        // On case-sensitive filesystems, moving to a different-case name is a genuine rename.
        await sandbox.moveFile('Documents/MixedCase.txt', 'Documents/mixedcase.txt');
        expect(await sandbox.exists('Documents/MixedCase.txt'), isFalse);
        expect(await sandbox.readAsString('Documents/mixedcase.txt'), 'case-payload');
      }
    });

    test('moveFile and moveFileSync still throw on missing source and move across distinct paths', () async {
      await expectLater(
        () => sandbox.moveFile('Documents/missing.txt', 'Documents/missing.txt'),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        () => sandbox.moveFileSync('Documents/missing.txt', 'Documents/missing.txt'),
        throwsA(isA<FileSystemException>()),
      );

      await sandbox.writeAsString('Documents/src.txt', 'move-me');
      await sandbox.moveFile('Documents/src.txt', 'Documents/dst.txt');
      expect(await sandbox.exists('Documents/src.txt'), isFalse);
      expect(await sandbox.readAsString('Documents/dst.txt'), 'move-me');

      sandbox.moveFileSync('Documents/dst.txt', 'Documents/dst2.txt');
      expect(sandbox.existsSync('Documents/dst.txt'), isFalse);
      expect(sandbox.readAsStringSync('Documents/dst2.txt'), 'move-me');
    });

    test('remove and removeSync refuse to delete sandbox root, documentsPath, and tempPath', () async {
      await sandbox.writeAsString('Documents/keep.txt', 'keep-doc');
      await sandbox.writeAsString('tmp/keep_tmp.txt', 'keep-tmp');

      final protectedInputs = <String>[
        sandbox.rootPath,
        '${sandbox.rootPath}/',
        '${sandbox.rootPath}///',
        '',
        '/',
        '.',
        '..',
        'Documents/..',
        sandbox.documentsPath,
        '${sandbox.documentsPath}/',
        'Documents',
        'Documents/',
        './Documents',
        sandbox.tempPath,
        '${sandbox.tempPath}/',
        'tmp',
        'tmp/',
      ];

      for (final target in protectedInputs) {
        await sandbox.remove(target);
        expect(
          Directory(sandbox.rootPath).existsSync(),
          isTrue,
          reason: 'remove("$target") must not delete sandbox root',
        );
        expect(
          Directory(sandbox.documentsPath).existsSync(),
          isTrue,
          reason: 'remove("$target") must not delete documentsPath',
        );
        expect(
          Directory(sandbox.tempPath).existsSync(),
          isTrue,
          reason: 'remove("$target") must not delete tempPath',
        );
        expect(await sandbox.readAsString('Documents/keep.txt'), 'keep-doc');
        expect(await sandbox.readAsString('tmp/keep_tmp.txt'), 'keep-tmp');

        sandbox.removeSync(target);
        expect(
          Directory(sandbox.rootPath).existsSync(),
          isTrue,
          reason: 'removeSync("$target") must not delete sandbox root',
        );
        expect(
          Directory(sandbox.documentsPath).existsSync(),
          isTrue,
          reason: 'removeSync("$target") must not delete documentsPath',
        );
        expect(
          Directory(sandbox.tempPath).existsSync(),
          isTrue,
          reason: 'removeSync("$target") must not delete tempPath',
        );
        expect(sandbox.readAsStringSync('Documents/keep.txt'), 'keep-doc');
        expect(sandbox.readAsStringSync('tmp/keep_tmp.txt'), 'keep-tmp');
      }

      // Symlink aliasing documentsPath or rootPath must also be refused.
      final docsAlias = Link('${sandbox.tempPath}/docs_alias');
      try {
        docsAlias.createSync(sandbox.documentsPath);
        await sandbox.remove('tmp/docs_alias');
        sandbox.removeSync('tmp/docs_alias');
        expect(Directory(sandbox.documentsPath).existsSync(), isTrue);
        expect(sandbox.readAsStringSync('Documents/keep.txt'), 'keep-doc');
      } on FileSystemException {
        // Ignore on platforms where symlink creation is restricted.
      }

      // Normal child files and subdirectories can still be removed.
      await sandbox.writeAsString('Documents/sub/deleteme.txt', 'bye');
      await sandbox.remove('Documents/sub/deleteme.txt');
      expect(await sandbox.exists('Documents/sub/deleteme.txt'), isFalse);

      sandbox.removeSync('Documents/sub');
      expect(sandbox.existsSync('Documents/sub'), isFalse);
      expect(sandbox.readAsStringSync('Documents/keep.txt'), 'keep-doc');
    });
  });
}

class _WsProxySpyHttpClient implements HttpClient {
  _WsProxySpyHttpClient(this._inner);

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
  Future<HttpClientRequest> getUrl(Uri url) => _inner.getUrl(url);

  @override
  void close({bool force = false}) => _inner.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
