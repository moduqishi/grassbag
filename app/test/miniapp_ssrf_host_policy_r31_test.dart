import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/ui_adapter/mini_app_host_policy.dart';
import 'package:grassbag/ui_adapter/mini_app_io_io.dart';
import 'package:grassbag/ui_adapter/scripting_package_importer.dart';
import 'package:grassbag/ui_adapter/scripting_runtime.dart';
import 'package:grassbag/ui_adapter/scripting_webview_bridge.dart';

void main() {
  group('Pure-Dart mini_app_host_policy', () {
    test('parses legacy 1~4 segment decimal, octal, and hex IPv4 literals', () {
      expect(tryParseMiniAppLegacyIpv4('127.1'), [127, 0, 0, 1]);
      expect(tryParseMiniAppLegacyIpv4('127.0.1'), [127, 0, 0, 1]);
      expect(tryParseMiniAppLegacyIpv4('0177.0.0.1'), [127, 0, 0, 1]);
      expect(tryParseMiniAppLegacyIpv4('0177.1'), [127, 0, 0, 1]);
      expect(tryParseMiniAppLegacyIpv4('0x7f000001'), [127, 0, 0, 1]);
      expect(tryParseMiniAppLegacyIpv4('0x7f.0.0.1'), [127, 0, 0, 1]);
      expect(tryParseMiniAppLegacyIpv4('0x7f.1'), [127, 0, 0, 1]);
      expect(tryParseMiniAppLegacyIpv4('2130706433'), [127, 0, 0, 1]);
      expect(tryParseMiniAppLegacyIpv4('0'), [0, 0, 0, 0]);
      expect(tryParseMiniAppLegacyIpv4('0.0'), [0, 0, 0, 0]);
      expect(tryParseMiniAppLegacyIpv4('0x0'), [0, 0, 0, 0]);
      expect(tryParseMiniAppLegacyIpv4('169.254.43518'), [169, 254, 169, 254]);
      expect(tryParseMiniAppLegacyIpv4('0251.0376.0251.0376'), [169, 254, 169, 254]);
      expect(tryParseMiniAppLegacyIpv4('0xa9fea9fe'), [169, 254, 169, 254]);
      expect(tryParseMiniAppLegacyIpv4('2852039166'), [169, 254, 169, 254]);

      // Public IPv4 forms parse cleanly and are NOT restricted.
      expect(tryParseMiniAppLegacyIpv4('93.184.216.34'), [93, 184, 216, 34]);
      expect(tryParseMiniAppLegacyIpv4('1572395042'), [93, 184, 216, 34]);
      expect(tryParseMiniAppLegacyIpv4('0x5db8d822'), [93, 184, 216, 34]);
      expect(isMiniAppRestrictedHost('93.184.216.34'), isFalse);
      expect(isMiniAppRestrictedHost('1572395042'), isFalse);
      expect(isMiniAppRestrictedHost('0x5db8d822'), isFalse);

      // Invalid / non-IPv4 inputs return null.
      expect(tryParseMiniAppLegacyIpv4('example.com'), isNull);
      expect(tryParseMiniAppLegacyIpv4('08.0.0.1'), isNull);
      expect(tryParseMiniAppLegacyIpv4('1.2.3.4.5'), isNull);
      expect(tryParseMiniAppLegacyIpv4('4294967296'), isNull);
    });

    test('blocks legacy IPv4, IPv4-mapped, IPv4-compatible, and NAT64 restricted targets', () {
      const restrictedHosts = <String>[
        // Legacy IPv4 loopback / unspecified / link-local
        '127.1',
        '127.0.1',
        '0177.0.0.1',
        '0177.1',
        '0x7f000001',
        '0x7f.1',
        '2130706433',
        '0',
        '0.0',
        '169.254.43518',
        '0251.0376.0251.0376',
        '0xa9fea9fe',
        '2852039166',
        // IPv4-mapped IPv6
        '::ffff:127.0.0.1',
        '[::ffff:127.0.0.1]',
        '::ffff:7f00:1',
        '::ffff:169.254.169.254',
        '::ffff:a9fe:a9fe',
        '::ffff:0.0.0.0',
        // IPv4-compatible IPv6
        '::127.0.0.1',
        '[::127.0.0.1]',
        '::169.254.169.254',
        '[::169.254.169.254]',
        '::0.0.0.2',
        // NAT64 well-known (64:ff9b::/96) & local-use (64:ff9b:1::/96)
        '64:ff9b::127.0.0.1',
        '[64:ff9b::127.0.0.1]',
        '64:ff9b::169.254.169.254',
        '[64:ff9b::169.254.169.254]',
        '64:ff9b::a9fe:a9fe',
        '64:ff9b::0.0.0.0',
        '64:ff9b:1::127.0.0.1',
        '64:ff9b:1::169.254.169.254',
        // Cloud metadata & local/loopback aliases
        'metadata.google.internal',
        'METADATA.GOOGLE.INTERNAL.',
        'sub.metadata.google.internal',
        'metadata.goog',
        'METADATA.GOOG.',
        'ip6-localhost',
        'IP6-LOOPBACK.',
        'localhost',
        'LOCALHOST.',
        'sub.localhost',
        'printer.local',
        'nas.local.',
      ];

      for (final host in restrictedHosts) {
        expect(
          isMiniAppRestrictedHost(host),
          isTrue,
          reason: 'Expected restricted host "$host" to be blocked',
        );
      }
    });

    test('fails closed on malformed IPv6 literals', () {
      const malformedIpv6 = <String>[
        '::1::2',
        '[::1::2]',
        '::ffff:999.0.0.1',
        '[::ffff:999.0.0.1]',
        'fe80::1::2',
        '2001:db8:::1',
        '[not-an-ip]',
        '[127.0.0.1]',
        '[::1',
        '::1]',
        '[]',
        ':',
      ];

      for (final host in malformedIpv6) {
        expect(
          isMiniAppMalformedIpv6Host(host),
          isTrue,
          reason: 'Expected "$host" to be flagged as malformed IPv6',
        );
        expect(
          isMiniAppRestrictedHost(host),
          isTrue,
          reason: 'Expected malformed IPv6 "$host" to fail closed in isMiniAppRestrictedHost',
        );
        expect(
          isMiniAppCloudMetadataOrLinkLocalHost(host),
          isTrue,
          reason: 'Expected malformed IPv6 "$host" to fail closed in metadata/link-local check',
        );
      }
    });

    test('allows normal public domains and public IPv4/IPv6 addresses', () {
      const publicHosts = <String>[
        'example.com',
        'api.github.com',
        'raw.githubusercontent.com',
        'notlocalhost',
        'localhost.example.com',
        'local.example.com',
        'metadata.example.com',
        '93.184.216.34',
        '1.1.1.1',
        '2606:2800:220:1:248:1893:25c8:1946',
        '[2606:2800:220:1:248:1893:25c8:1946]',
        '::ffff:93.184.216.34',
        '64:ff9b::93.184.216.34',
      ];

      for (final host in publicHosts) {
        expect(
          isMiniAppRestrictedHost(host),
          isFalse,
          reason: 'Expected public host "$host" to be allowed',
        );
        expect(
          isMiniAppCloudMetadataOrLinkLocalHost(host),
          isFalse,
          reason: 'Expected public host "$host" not to match metadata/link-local',
        );
      }
    });
  });

  group('GbScriptingWebViewSession URL & host policy hardening', () {
    test('rejects SSRF bypass hosts, userInfo credentials, backslashes, and control chars', () {
      const blockedUrls = <String>[
        // Legacy IPv4 bypass vectors
        'https://127.1/secret',
        'http://0177.0.0.1/secret',
        'http://0x7f000001/secret',
        'http://2130706433/secret',
        'http://0/secret',
        'http://169.254.43518/latest/meta-data/',
        // IPv4-compat & NAT64 IPv6 bypass vectors
        'http://[::127.0.0.1]/secret',
        'http://[::169.254.169.254]/meta',
        'http://[64:ff9b::127.0.0.1]/secret',
        'http://[64:ff9b::169.254.169.254]/meta',
        // Cloud metadata & local aliases
        'http://metadata.google.internal/computeMetadata/v1/',
        'https://metadata.goog/computeMetadata/v1/',
        'http://ip6-localhost:8080/',
        'http://ip6-loopback:8080/',
        'http://printer.local/status',
        // userInfo credentials
        'https://safe.example@127.1/',
        'https://user:pass@example.com/ok',
        'https://@example.com/ok',
        // Backslashes
        r'https://example.com\@127.0.0.1/',
        r'https://example.com\foo',
        r'https:\\example.com/bar',
        // ASCII control characters
        'https://example.com/a\r\nX-Injected: 1',
        'https://example.com/a\nb',
        'https://example.com/\tpath',
        'https://example.com/\x00null',
        'https://example.com/\x1fctrl',
        'https://example.com/\x7fdel',
      ];

      for (final url in blockedUrls) {
        expect(
          GbScriptingWebViewSession.isAllowedNavigationUrl(url),
          isFalse,
          reason: 'Expected isAllowedNavigationUrl to reject "$url"',
        );
        expect(
          GbScriptingWebViewSession.isAllowedWebViewNavigationRequest(url),
          isFalse,
          reason: 'Expected isAllowedWebViewNavigationRequest to reject "$url"',
        );
      }

      // Malformed IPv6 host directly passed to isLoopbackOrLinkLocalHost fails closed.
      expect(GbScriptingWebViewSession.isLoopbackOrLinkLocalHost('::1::2'), isTrue);
      expect(GbScriptingWebViewSession.isLoopbackOrLinkLocalHost('::ffff:999.0.0.1'), isTrue);
    });

    test('allows normal public URLs including @ in path/query and safe data: media', () {
      const allowedUrls = <String>[
        'https://example.com/docs',
        'https://example.com/@username/profile?email=a@b.com#sec@1',
        'https://93.184.216.34/index.html',
        'https://[2606:2800:220:1:248:1893:25c8:1946]/index.html',
        'about:blank',
      ];

      for (final url in allowedUrls) {
        expect(
          GbScriptingWebViewSession.isAllowedNavigationUrl(url),
          isTrue,
          reason: 'Expected isAllowedNavigationUrl to allow "$url"',
        );
        expect(
          GbScriptingWebViewSession.isAllowedWebViewNavigationRequest(url),
          isTrue,
          reason: 'Expected isAllowedWebViewNavigationRequest to allow "$url"',
        );
      }

      expect(
        GbScriptingWebViewSession.isAllowedNavigationUrl('data:text/plain,hello@world'),
        isTrue,
      );
      expect(
        GbScriptingWebViewSession.isAllowedNavigationUrl('data:text/plain,hello\r\nworld'),
        isFalse,
      );
    });

    test('loadHTML drops unsafe baseUrl (userInfo, backslash, control chars, SSRF host)', () async {
      final engine = ScriptingEngine(
        files: const {'index.tsx': 'export const ok = true;'},
        entryFile: 'index.tsx',
        hostBindingsBuilder: (_) => const <String, Object?>{},
      );
      addTearDown(engine.dispose);
      final session = GbScriptingWebViewSession(engine: engine);
      addTearDown(session.dispose);

      for (final badBase in <String>[
        'https://safe.example@127.1/',
        'https://user:pass@example.com/',
        r'https://example.com\evil',
        'https://example.com/\r\n',
        'http://127.1/',
        'http://0177.0.0.1/',
        'http://metadata.google.internal/',
        'http://[64:ff9b::169.254.169.254]/',
      ]) {
        await session.loadHTML('<h1>hi</h1>', base: badBase);
        expect(
          session.baseUrl,
          isNull,
          reason: 'Expected unsafe baseUrl "$badBase" to be sanitized to null',
        );
      }

      await session.loadHTML('<h1>hi</h1>', base: 'https://example.com/app/');
      expect(session.baseUrl, 'https://example.com/app/');
    });
  });

  group('ScriptingPackageImporter.acceptsDownload unified SSRF policy', () {
    test('blocks all SSRF bypass vectors, control characters, and credentials', () {
      const blocked = <String>[
        'https://127.1/app.scripting',
        'https://0177.0.0.1/app.scripting',
        'https://0x7f000001/app.scripting',
        'https://2130706433/app.scripting',
        'https://0/app.scripting',
        'https://169.254.43518/app.scripting',
        'https://[::127.0.0.1]/app.scripting',
        'https://[::169.254.169.254]/app.scripting',
        'https://[64:ff9b::127.0.0.1]/app.scripting',
        'https://[64:ff9b::169.254.169.254]/app.scripting',
        'https://metadata.google.internal/app.scripting',
        'https://metadata.goog/app.scripting',
        'https://ip6-localhost/app.scripting',
        'https://ip6-loopback/app.scripting',
        'https://nas.local/app.scripting',
        'https://safe.example@127.1/app.scripting',
        'https://@example.com/app.scripting',
        r'https://example.com\app.scripting',
        'https://example.com/app.scripting\r\n',
        'https://example.com/app.scripting\x00',
      ];

      for (final url in blocked) {
        expect(
          ScriptingPackageImporter.acceptsDownload(url),
          isFalse,
          reason: 'Expected acceptsDownload("$url") to be false',
        );
      }
    });

    test('allows normal public HTTPS script download URLs', () {
      const allowed = <String>[
        'https://raw.githubusercontent.com/moduqishi/grassbag/main/demo/index.tsx',
        'https://example.com/@author/demo.scripting',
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
  });

  group('mini_app_io_io unified SSRF host & DNS policy', () {
    test('validateMiniAppInitialTarget blocks metadata/link-local aliases & legacy/NAT64 IP literals', () {
      const alwaysBlocked = <String>[
        'http://169.254.43518/latest/meta-data/',
        'http://0251.0376.0251.0376/meta',
        'http://0xa9fea9fe/meta',
        'http://[::169.254.169.254]/meta',
        'http://[64:ff9b::169.254.169.254]/meta',
        'http://[64:ff9b:1::169.254.169.254]/meta',
        'http://metadata.google.internal/computeMetadata/v1/',
        'https://metadata.goog/computeMetadata/v1/',
        'http://printer.local/api',
      ];
      for (final raw in alwaysBlocked) {
        final uri = Uri.parse(raw);
        expect(
          () => validateMiniAppInitialTarget(targetUri: uri, blockLoopback: false),
          throwsA(isA<StateError>()),
          reason: 'Expected "$raw" to be blocked when blockLoopback=false',
        );
        expect(
          () => validateMiniAppInitialTarget(targetUri: uri, blockLoopback: true),
          throwsA(isA<StateError>()),
          reason: 'Expected "$raw" to be blocked when blockLoopback=true',
        );
      }

      const loopbackBlockedOnScriptImport = <String>[
        'http://127.1/script.tsx',
        'http://0177.0.0.1/script.tsx',
        'http://0x7f000001/script.tsx',
        'http://2130706433/script.tsx',
        'http://0/script.tsx',
        'http://[::127.0.0.1]/script.tsx',
        'http://[64:ff9b::127.0.0.1]/script.tsx',
        'http://ip6-localhost/script.tsx',
        'http://ip6-loopback/script.tsx',
      ];
      for (final raw in loopbackBlockedOnScriptImport) {
        final uri = Uri.parse(raw);
        expect(
          () => validateMiniAppInitialTarget(targetUri: uri, blockLoopback: true),
          throwsA(isA<StateError>()),
          reason: 'Expected "$raw" to be blocked when blockLoopback=true',
        );
      }

      // Malformed IPv6 host fails closed in IO helpers too.
      expect(isMiniAppLinkLocalHost('::1::2'), isTrue);
      expect(isMiniAppLoopbackOrLinkLocalHost('::ffff:999.0.0.1'), isTrue);
    });

    test('blocks DNS-resolved IPv4-compatible and NAT64 loopback/metadata InternetAddresses', () {
      final externalUri = Uri.parse('https://api.example.com/v1');

      for (final ip in <String>[
        '::169.254.169.254',
        '64:ff9b::169.254.169.254',
        '64:ff9b:1::169.254.169.254',
      ]) {
        final addr = InternetAddress(ip);
        expect(isMiniAppLinkLocalAddress(addr), isTrue, reason: 'Expected $ip link-local');
        expect(
          () => validateMiniAppInitialTarget(
            targetUri: externalUri,
            blockLoopback: false,
            resolvedTargetAddresses: [addr],
          ),
          throwsA(isA<StateError>()),
          reason: 'Expected DNS resolution to $ip to be blocked',
        );
      }

      for (final ip in <String>[
        '::127.0.0.1',
        '64:ff9b::127.0.0.1',
        '64:ff9b:1::127.0.0.1',
      ]) {
        final addr = InternetAddress(ip);
        expect(isMiniAppLoopbackAddress(addr), isTrue, reason: 'Expected $ip loopback');
        expect(
          () => validateMiniAppHttpRedirectTarget(
            initialUri: externalUri,
            targetUri: Uri.parse('https://redir.example.com/next'),
            resolvedTargetAddresses: [addr],
          ),
          throwsA(isA<StateError>()),
          reason: 'Expected redirect DNS resolution to $ip to be blocked',
        );
      }
    });

    test('validateMiniAppHttpRedirectTarget blocks external redirect to legacy IPv4, NAT64, and aliases', () {
      final initialUri = Uri.parse('https://api.example.com/start');
      const blockedTargets = <String>[
        'http://127.1/admin',
        'http://0177.0.0.1/admin',
        'http://0x7f000001/admin',
        'http://2130706433/admin',
        'http://0/admin',
        'http://169.254.43518/meta',
        'http://[::127.0.0.1]/admin',
        'http://[::169.254.169.254]/meta',
        'http://[64:ff9b::127.0.0.1]/admin',
        'http://[64:ff9b::169.254.169.254]/meta',
        'http://metadata.google.internal/computeMetadata/v1/',
        'http://metadata.goog/computeMetadata/v1/',
        'http://ip6-localhost/admin',
        'http://ip6-loopback/admin',
        'http://nas.local/admin',
      ];
      for (final raw in blockedTargets) {
        expect(
          () => validateMiniAppHttpRedirectTarget(
            initialUri: initialUri,
            targetUri: Uri.parse(raw),
          ),
          throwsA(isA<StateError>()),
          reason: 'Expected external redirect to "$raw" to be blocked',
        );
      }

      // Public redirect remains allowed.
      expect(
        () => validateMiniAppHttpRedirectTarget(
          initialUri: initialUri,
          targetUri: Uri.parse('https://cdn.example.com/file.json'),
        ),
        returnsNormally,
      );
    });

    test('resolveMiniAppProxyForUri forces DIRECT for legacy IPv4, IPv4-compat, NAT64, and ip6-* loopback', () {
      const proxyEnv = <String, String>{
        'http_proxy': 'http://proxy.example.invalid:8080',
        'https_proxy': 'http://secure-proxy.example.invalid:8443',
      };
      const loopbackUris = <String>[
        'http://127.1:8080/api',
        'http://0177.0.0.1:8080/api',
        'http://0x7f000001:8080/api',
        'http://2130706433:8080/api',
        'http://ip6-localhost:8080/api',
        'http://ip6-loopback:8080/api',
        'http://[::127.0.0.1]:8080/api',
        'http://[64:ff9b::127.0.0.1]:8080/api',
      ];
      for (final raw in loopbackUris) {
        expect(
          resolveMiniAppProxyForUri(Uri.parse(raw), environment: proxyEnv),
          'DIRECT',
          reason: 'Expected "$raw" to bypass proxy with DIRECT',
        );
      }
    });
  });
}
