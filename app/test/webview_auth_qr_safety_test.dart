import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/ui/common/qr_pair_scanner_page.dart';
import 'package:grassbag/ui/web/deepseek_signin_page.dart';
import 'package:grassbag/ui/web/official_web_page.dart';
import 'package:grassbag/ui/web/web_ssl_utils.dart';

class _FakePlatformUrl {
  const _FakePlatformUrl(this.url);
  final String url;
}

class _FakePlatformHost {
  const _FakePlatformHost(this.host);
  final String host;
}

class _FakeSslWrapper {
  const _FakeSslWrapper(this.platform);
  final Object? platform;
}

class _FakeUrlAndHost {
  const _FakeUrlAndHost({this.url, this.host});
  final String? url;
  final String? host;
}

class _ThrowingSslError {
  Object get platform => throw StateError('platform getter failed');
  String get url => throw StateError('url getter failed');
  String get host => throw StateError('host getter failed');
}

void main() {
  group('WebSSL & Same-Origin Cookie Capture Guard', () {
    test('isSameHostPort & canCaptureWebViewCookies allow exact same host+port', () {
      expect(
        isSameHostPort('https://dsh.example.com/login', 'https://dsh.example.com'),
        isTrue,
      );
      expect(
        isSameHostPort('https://DSH.Example.COM:443/app', 'https://dsh.example.com/'),
        isTrue,
      );
      expect(
        isSameHostPort('http://192.168.1.20:80/web', 'http://192.168.1.20'),
        isTrue,
      );
      expect(
        canCaptureWebViewCookies(
          currentUrl: 'https://box.lan:3080/oauth/done?ok=1',
          targetBaseAddress: 'https://box.lan:3080',
        ),
        isTrue,
      );
    });

    test('isSameHostPort & canCaptureWebViewCookies reject cross-host, cross-port, empty, non-http, and SSO URLs', () {
      const target = 'https://dsh.corp.example:8443';

      // Third-party SSO / IdP domains
      expect(
        canCaptureWebViewCookies(
          currentUrl: 'https://accounts.google.com/o/oauth2/auth',
          targetBaseAddress: target,
        ),
        isFalse,
      );
      expect(
        canCaptureWebViewCookies(
          currentUrl: 'https://sso.okta.com/login/default',
          targetBaseAddress: target,
        ),
        isFalse,
      );
      expect(
        canCaptureWebViewCookies(
          currentUrl: 'https://dsh.corp.example.evil.com:8443/login',
          targetBaseAddress: target,
        ),
        isFalse,
      );

      // Cross-port on same host
      expect(
        canCaptureWebViewCookies(
          currentUrl: 'https://dsh.corp.example:3080/login',
          targetBaseAddress: target,
        ),
        isFalse,
      );
      expect(
        canCaptureWebViewCookies(
          currentUrl: 'https://dsh.corp.example/login',
          targetBaseAddress: target,
        ),
        isFalse,
      );

      // Scheme mismatch with default ports (80 vs 443)
      expect(
        canCaptureWebViewCookies(
          currentUrl: 'http://dsh.corp.example/login',
          targetBaseAddress: 'https://dsh.corp.example',
        ),
        isFalse,
      );

      // Empty, blank, non-HTTP(S), malformed URLs
      expect(canCaptureWebViewCookies(currentUrl: '', targetBaseAddress: target), isFalse);
      expect(canCaptureWebViewCookies(currentUrl: null, targetBaseAddress: target), isFalse);
      expect(canCaptureWebViewCookies(currentUrl: 'about:blank', targetBaseAddress: target), isFalse);
      expect(canCaptureWebViewCookies(currentUrl: 'javascript:alert(1)', targetBaseAddress: target), isFalse);
      expect(canCaptureWebViewCookies(currentUrl: 'file:///etc/passwd', targetBaseAddress: target), isFalse);
      expect(canCaptureWebViewCookies(currentUrl: 'data:text/html,hi', targetBaseAddress: target), isFalse);
    });

    test('collectSameOriginWebViewCookies blocks BOTH native cookie store and document.cookie on third-party SSO URL', () async {
      var nativeReads = 0;
      var jsReads = 0;

      final result = await collectSameOriginWebViewCookies(
        currentUrl: 'https://login.microsoftonline.com/common/oauth2',
        targetBaseAddress: 'https://dsh.internal.lan:3080',
        readNativeCookies: (url) async {
          nativeReads++;
          return 'dsh-auth-1=leaked';
        },
        readDocumentCookie: () async {
          jsReads++;
          return '"ESTSAUTH=third-party-sso-secret"';
        },
      );

      expect(result, isEmpty);
      expect(nativeReads, 0);
      expect(jsReads, 0);
    });

    test('collectSameOriginWebViewCookies blocks cross-port and empty URL before invoking readers', () async {
      var nativeReads = 0;
      var jsReads = 0;

      for (final badUrl in ['', 'about:blank', 'https://dsh.lan:9999/auth', 'http://dsh.lan:3080/auth']) {
        final res = await collectSameOriginWebViewCookies(
          currentUrl: badUrl,
          targetBaseAddress: 'https://dsh.lan:443',
          readNativeCookies: (_) async {
            nativeReads++;
            return 'a=1';
          },
          readDocumentCookie: () async {
            jsReads++;
            return '"b=2"';
          },
        );
        expect(res, isEmpty, reason: 'URL $badUrl must be blocked');
      }

      expect(nativeReads, 0);
      expect(jsReads, 0);
    });

    test('collectSameOriginWebViewCookies allows same-origin native merge and JS fallback', () async {
      final readUrls = <String>[];
      var jsCalls = 0;

      // Case 1: Native cookies present -> merges base + current, skips JS fallback
      final nativeResult = await collectSameOriginWebViewCookies(
        currentUrl: 'https://dsh.lan:3080/chat',
        targetBaseAddress: 'https://dsh.lan:3080',
        readNativeCookies: (url) async {
          readUrls.add(url);
          if (url == 'https://dsh.lan:3080') return 'a=1; dsh-auth-1=old';
          return 'dsh-auth-1=fresh; b=2';
        },
        readDocumentCookie: () async {
          jsCalls++;
          return '"js=should-not-run"';
        },
      );
      expect(readUrls, ['https://dsh.lan:3080', 'https://dsh.lan:3080/chat']);
      expect(jsCalls, 0);
      expect(nativeResult, 'a=1; dsh-auth-1=fresh; b=2');

      // Case 2: Native cookies empty -> safely falls back to document.cookie on same origin
      final jsFallbackResult = await collectSameOriginWebViewCookies(
        currentUrl: 'https://dsh.lan:3080/chat',
        targetBaseAddress: 'https://dsh.lan:3080',
        readNativeCookies: (_) async => '',
        readDocumentCookie: () async {
          jsCalls++;
          return '"dsh-auth-session=xyz123; theme=dark"';
        },
      );
      expect(jsCalls, 1);
      expect(jsFallbackResult, 'dsh-auth-session=xyz123; theme=dark');
    });

    test('collectSameOriginWebViewCookies aborts JS fallback if WebView navigated to third-party SSO mid-flight', () async {
      var liveUrl = 'https://dsh.lan:3080/login';
      var jsCalls = 0;

      final result = await collectSameOriginWebViewCookies(
        currentUrl: liveUrl,
        targetBaseAddress: 'https://dsh.lan:3080',
        getCurrentUrl: () => liveUrl,
        readNativeCookies: (_) async {
          // Simulate redirect to third-party IdP while reading native cookies
          liveUrl = 'https://idp.example.org/authorize';
          return '';
        },
        readDocumentCookie: () async {
          jsCalls++;
          return '"idp_session=secret"';
        },
      );

      expect(result, isEmpty);
      expect(jsCalls, 0);
    });

    test('collectSameOriginWebViewCookies discards JS result if WebView navigated away during JS eval', () async {
      var liveUrl = 'https://dsh.lan:3080/login';

      final result = await collectSameOriginWebViewCookies(
        currentUrl: liveUrl,
        targetBaseAddress: 'https://dsh.lan:3080',
        getCurrentUrl: () => liveUrl,
        readNativeCookies: (_) async => '',
        readDocumentCookie: () async {
          liveUrl = 'https://evil-idp.example.net/cb';
          return '"idp_tok=secret"';
        },
      );

      expect(result, isEmpty);
    });
  });

  group('SSL Error Host Extraction', () {
    test('extractSslErrorHost handles platform wrappers, direct url/host, IPv6, ports, and invalid inputs', () {
      // Android-style platform wrapper with URL
      expect(
        extractSslErrorHost(const _FakeSslWrapper(_FakePlatformUrl('https://Local-Box.LAN:3080/login'))),
        'local-box.lan',
      );
      // OfficialWebPage delegates to shared utility
      expect(
        OfficialWebPage.extractSslErrorHost(
          const _FakeSslWrapper(_FakePlatformUrl('https://Local-Box.LAN:3080/login')),
        ),
        'local-box.lan',
      );
      // iOS/macOS-style platform wrapper with host
      expect(
        extractSslErrorHost(const _FakeSslWrapper(_FakePlatformHost('  My-Mac.Local  '))),
        'my-mac.local',
      );
      // IPv6 host with brackets and port
      expect(
        extractSslErrorHost(const _FakePlatformHost('[2001:db8::1]:8443')),
        '2001:db8::1',
      );
      // Bare IPv6 host
      expect(
        extractSslErrorHost(const _FakePlatformHost('::1')),
        '::1',
      );
      // Host with port
      expect(
        extractSslErrorHost(const _FakePlatformHost('Dev.Box.Lan:8443')),
        'dev.box.lan',
      );
      // Host field containing full URL
      expect(
        extractSslErrorHost(const _FakePlatformHost('https://Sub.Host.Test:443/path')),
        'sub.host.test',
      );
      // Falls back from empty url to valid host
      expect(
        extractSslErrorHost(const _FakeUrlAndHost(url: '   ', host: 'fallback.local')),
        'fallback.local',
      );
      // Whitespace/empty/invalid inputs return null safely
      expect(extractSslErrorHost(const _FakePlatformUrl('   ')), isNull);
      expect(extractSslErrorHost(const _FakePlatformUrl('about:blank')), isNull);
      expect(extractSslErrorHost(const _FakePlatformHost('   ')), isNull);
      expect(extractSslErrorHost(const _FakePlatformHost('bad/host name')), isNull);
      expect(extractSslErrorHost(_ThrowingSslError()), isNull);
      expect(extractSslErrorHost(Object()), isNull);
    });
  });

  group('WebSessionCookiePolicy', () {
    test('default standard policy recognizes valid session cookies and rejects empty or value-only matches', () {
      const policy = WebSessionCookiePolicy.standard;

      expect(policy.hasAuthCookie('dsh-auth-v1=abc123'), isTrue);
      expect(policy.hasAuthCookie('theme=dark; dsh-auth-token=xyz; lang=zh'), isTrue);

      // Empty value or substring only in cookie value should not match
      expect(policy.hasAuthCookie('dsh-auth-v1='), isFalse);
      expect(policy.hasAuthCookie('note=contains-dsh-auth-in-value'), isFalse);
      expect(policy.hasAuthCookie(''), isFalse);
      expect(policy.hasAuthCookie('   '), isFalse);

      // shouldPersistCookies behavior
      expect(
        policy.shouldPersistCookies(cookieHeader: 'theme=dark', hasSavedCookie: false),
        isTrue,
      );
      expect(
        policy.shouldPersistCookies(cookieHeader: 'theme=dark', hasSavedCookie: true),
        isFalse,
      );
      expect(
        policy.shouldPersistCookies(cookieHeader: 'dsh-auth-1=tok', hasSavedCookie: true),
        isTrue,
      );
      expect(
        policy.shouldPersistCookies(cookieHeader: '   ', hasSavedCookie: false),
        isFalse,
      );
    });

    test('supports custom injectable matcher for kernel adapter decoupling', () {
      final customPolicy = WebSessionCookiePolicy(
        isSessionCookie: (header) => header.contains('kernel-sid='),
      );

      expect(customPolicy.hasAuthCookie('kernel-sid=999'), isTrue);
      expect(customPolicy.hasAuthCookie('dsh-auth-1=legacy'), isFalse);
      expect(
        customPolicy.shouldPersistCookies(
          cookieHeader: 'kernel-sid=999',
          hasSavedCookie: true,
        ),
        isTrue,
      );
      expect(
        customPolicy.shouldPersistCookies(
          cookieHeader: 'dsh-auth-1=legacy',
          hasSavedCookie: true,
        ),
        isFalse,
      );
    });
  });

  group('DeepSeekSignInPage Poll Re-entrancy & Dispose Cancellation', () {
    test('DeepSeekPollGate prevents concurrent stacked polls and recovers after completion or error', () async {
      final gate = DeepSeekPollGate();
      final firstCompleter = Completer<void>();
      var calls = 0;

      // Start first slow poll
      final firstRun = gate.runIfIdle(() async {
        calls++;
        await firstCompleter.future;
      });
      expect(gate.isInFlight, isTrue);

      // Overlapping ticks while in-flight must be dropped
      expect(
        await gate.runIfIdle(() async {
          calls++;
        }),
        isFalse,
      );
      expect(
        await gate.runIfIdle(() async {
          calls++;
        }),
        isFalse,
      );
      expect(calls, 1);

      // Complete first poll -> gate becomes idle
      firstCompleter.complete();
      expect(await firstRun, isTrue);
      expect(gate.isInFlight, isFalse);

      // canRun=false skips without setting inFlight
      expect(
        await gate.runIfIdle(
          () async {
            calls++;
          },
          canRun: () => false,
        ),
        isFalse,
      );
      expect(calls, 1);
      expect(gate.isInFlight, isFalse);

      // Error inside action still releases the re-entrancy lock
      await expectLater(
        gate.runIfIdle(() async {
          calls++;
          throw StateError('network timeout');
        }),
        throwsStateError,
      );
      expect(calls, 2);
      expect(gate.isInFlight, isFalse);

      // Next poll succeeds after error recovery
      expect(
        await gate.runIfIdle(() async {
          calls++;
        }),
        isTrue,
      );
      expect(calls, 3);
    });

    test('shouldCancelOAuthOnDispose cancels only unfinished in-app attempts once', () {
      // Programmatically popped while OAuth still running -> must cancel
      expect(
        shouldCancelOAuthOnDispose(
          completed: false,
          handedOffExternally: false,
          cancelAlreadySent: false,
          isAccountSignedIn: false,
        ),
        isTrue,
      );
      // Already completed -> do not cancel
      expect(
        shouldCancelOAuthOnDispose(
          completed: true,
          handedOffExternally: false,
          cancelAlreadySent: false,
          isAccountSignedIn: false,
        ),
        isFalse,
      );
      // Handed off to external browser / copied URL -> keep OAuth session alive
      expect(
        shouldCancelOAuthOnDispose(
          completed: false,
          handedOffExternally: true,
          cancelAlreadySent: false,
          isAccountSignedIn: false,
        ),
        isFalse,
      );
      // Already cancelled via back button -> do not double-cancel
      expect(
        shouldCancelOAuthOnDispose(
          completed: false,
          handedOffExternally: false,
          cancelAlreadySent: true,
          isAccountSignedIn: false,
        ),
        isFalse,
      );
      // Already signed in -> do not cancel
      expect(
        shouldCancelOAuthOnDispose(
          completed: false,
          handedOffExternally: false,
          cancelAlreadySent: false,
          isAccountSignedIn: true,
        ),
        isFalse,
      );
    });
  });

  group('QR Scanner Image Size Guard & Camera Lifecycle Coordinator', () {
    test('validateQrImageByteLength enforces empty and 20 MiB upper bound', () {
      expect(validateQrImageByteLength(0), QrImageValidationResult.empty);
      expect(validateQrImageByteLength(-5), QrImageValidationResult.empty);
      expect(validateQrImageByteLength(1), QrImageValidationResult.ok);
      expect(validateQrImageByteLength(kMaxQrImageBytes), QrImageValidationResult.ok);
      expect(validateQrImageByteLength(kMaxQrImageBytes + 1), QrImageValidationResult.tooLarge);
    });

    test('QrScannerLifecycleCoordinator orders stop before dispose, is idempotent, and blocks post-dispose starts', () async {
      final events = <String>[];
      final coordinator = QrScannerLifecycleCoordinator(
        onStart: () async => events.add('start'),
        onStop: () async => events.add('stop'),
        onDispose: () async => events.add('dispose'),
      );

      expect(await coordinator.start(), isTrue);
      await coordinator.stop();

      // Dispose twice concurrently -> idempotent, stop strictly before dispose
      final d1 = coordinator.dispose();
      final d2 = coordinator.dispose();
      expect(coordinator.isDisposed, isTrue);
      await Future.wait([d1, d2]);

      // Any start / restart / camera task after dispose is ignored
      expect(await coordinator.start(), isFalse);
      expect(await coordinator.restart(), isFalse);
      expect(
        await coordinator.runCameraTask<String>(() async {
          events.add('analyze');
          return 'should-not-run';
        }),
        isNull,
      );
      await coordinator.stop();

      expect(events, ['start', 'stop', 'stop', 'dispose']);
    });

    test('QrScannerLifecycleCoordinator serializes in-flight gallery analyzeImage with dispose and drops queued restart', () async {
      final events = <String>[];
      final analyzeStarted = Completer<void>();
      final analyzeGate = Completer<void>();

      final coordinator = QrScannerLifecycleCoordinator(
        onStart: () async => events.add('start'),
        onStop: () async => events.add('stop'),
        onDispose: () async => events.add('dispose'),
      );

      // Start an in-flight gallery analyzeImage task and wait until it begins executing
      final analyzeFuture = coordinator.runCameraTask<String>(() async {
        events.add('analyze:begin');
        analyzeStarted.complete();
        await analyzeGate.future;
        events.add('analyze:end');
        return 'ok';
      });
      await analyzeStarted.future;

      // While analyzeImage is running, lifecycle resume queues a restart, then page disposes
      final queuedRestart = coordinator.restart();
      final disposeFuture = coordinator.dispose();

      // Release analyzeImage
      analyzeGate.complete();

      expect(await analyzeFuture, 'ok');
      // Queued restart must be cancelled because dispose flipped _disposed synchronously
      expect(await queuedRestart, isFalse);
      await disposeFuture;

      expect(events, ['analyze:begin', 'analyze:end', 'stop', 'dispose']);
    });

    test('QrScannerLifecycleCoordinator cancels queued-but-not-started tasks when dispose runs synchronously', () async {
      final events = <String>[];
      final coordinator = QrScannerLifecycleCoordinator(
        onStart: () async => events.add('start'),
        onStop: () async => events.add('stop'),
        onDispose: () async => events.add('dispose'),
      );

      final queuedAnalyze = coordinator.runCameraTask<String>(() async {
        events.add('analyze');
        return 'ok';
      });
      final queuedStart = coordinator.start();
      final disposeFuture = coordinator.dispose();

      expect(await queuedAnalyze, isNull);
      expect(await queuedStart, isFalse);
      await disposeFuture;

      expect(events, ['stop', 'dispose']);
    });

    test('QrScannerLifecycleCoordinator still runs dispose cleanly if an earlier camera task throws', () async {
      final events = <String>[];
      final coordinator = QrScannerLifecycleCoordinator(
        onStart: () async => events.add('start'),
        onStop: () async => events.add('stop'),
        onDispose: () async => events.add('dispose'),
      );

      await expectLater(
        coordinator.runCameraTask<void>(() async {
          events.add('task:fail');
          throw StateError('camera hardware busy');
        }),
        throwsStateError,
      );

      await coordinator.dispose();
      expect(events, ['task:fail', 'stop', 'dispose']);
    });
  });
}
