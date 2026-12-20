import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/ui_adapter/mini_app_host_policy.dart';
import 'package:grassbag/ui_adapter/mini_app_io_io.dart';
import 'package:grassbag/ui_adapter/scripting_package_importer.dart';
import 'package:grassbag/ui_adapter/scripting_webview_bridge.dart';

void main() {
  group('R43-A3: extractMiniAppEmbeddedIpv4FromIpv6', () {
    test('extracts IPv4 from IPv4-translated (::ffff:0:0:0/96)', () {
      expect(
        extractMiniAppEmbeddedIpv4FromIpv6(
          Uri.parseIPv6Address('::ffff:0:127.0.0.1'),
        ),
        [127, 0, 0, 1],
      );
      expect(
        extractMiniAppEmbeddedIpv4FromIpv6(
          Uri.parseIPv6Address('::ffff:0:a9fe:a9fe'),
        ),
        [169, 254, 169, 254],
      );
      expect(
        extractMiniAppEmbeddedIpv4FromIpv6(
          Uri.parseIPv6Address('::ffff:0:100.100.100.200'),
        ),
        [100, 100, 100, 200],
      );
      expect(
        extractMiniAppEmbeddedIpv4FromIpv6(
          Uri.parseIPv6Address('::ffff:0:0.0.0.0'),
        ),
        [0, 0, 0, 0],
      );
      expect(
        extractMiniAppEmbeddedIpv4FromIpv6(
          Uri.parseIPv6Address('::ffff:0:93.184.216.34'),
        ),
        [93, 184, 216, 34],
      );
    });

    test('extracts IPv4 from NAT64 local-use full /48 (64:ff9b:1::/48)', () {
      expect(
        extractMiniAppEmbeddedIpv4FromIpv6(
          Uri.parseIPv6Address('64:ff9b:1::127.0.0.1'),
        ),
        [127, 0, 0, 1],
      );
      expect(
        extractMiniAppEmbeddedIpv4FromIpv6(
          Uri.parseIPv6Address('64:ff9b:1:1234::127.0.0.1'),
        ),
        [127, 0, 0, 1],
      );
      expect(
        extractMiniAppEmbeddedIpv4FromIpv6(
          Uri.parseIPv6Address('64:ff9b:1:abcd:ef01:2345:169.254.169.254'),
        ),
        [169, 254, 169, 254],
      );
      expect(
        extractMiniAppEmbeddedIpv4FromIpv6(
          Uri.parseIPv6Address('64:ff9b:1:ffff:ffff:ffff:100.100.100.200'),
        ),
        [100, 100, 100, 200],
      );
    });

    test('extracts IPv4 from 6to4 (2002::/16 bytes 2..5)', () {
      expect(
        extractMiniAppEmbeddedIpv4FromIpv6(
          Uri.parseIPv6Address('2002:7f00:0001::1'),
        ),
        [127, 0, 0, 1],
      );
      expect(
        extractMiniAppEmbeddedIpv4FromIpv6(
          Uri.parseIPv6Address('2002:a9fe:a9fe::'),
        ),
        [169, 254, 169, 254],
      );
      expect(
        extractMiniAppEmbeddedIpv4FromIpv6(
          Uri.parseIPv6Address('2002:6464:64c8:1234::5678'),
        ),
        [100, 100, 100, 200],
      );
      expect(
        extractMiniAppEmbeddedIpv4FromIpv6(
          Uri.parseIPv6Address('2002:5db8:d822::1'),
        ),
        [93, 184, 216, 34],
      );
    });

    test('extracts bitwise-inverted IPv4 from Teredo (2001:0000::/32 bytes 12..15)', () {
      // 127.0.0.1 -> ~[0x7f, 0x00, 0x00, 0x01] = [0x80, 0xff, 0xff, 0xfe]
      expect(
        extractMiniAppEmbeddedIpv4FromIpv6(
          Uri.parseIPv6Address('2001:0000:4136:e378:8000:63bf:80ff:fffe'),
        ),
        [127, 0, 0, 1],
      );
      // 169.254.169.254 -> ~[0xa9, 0xfe, 0xa9, 0xfe] = [0x56, 0x01, 0x56, 0x01]
      expect(
        extractMiniAppEmbeddedIpv4FromIpv6(
          Uri.parseIPv6Address('2001:0000::5601:5601'),
        ),
        [169, 254, 169, 254],
      );
      // 100.100.100.200 -> ~[0x64, 0x64, 0x64, 0xc8] = [0x9b, 0x9b, 0x9b, 0x37]
      expect(
        extractMiniAppEmbeddedIpv4FromIpv6(
          Uri.parseIPv6Address('2001:0::9b9b:9b37'),
        ),
        [100, 100, 100, 200],
      );
      // 0.0.0.0 -> ~[0x00, 0x00, 0x00, 0x00] = [0xff, 0xff, 0xff, 0xff]
      expect(
        extractMiniAppEmbeddedIpv4FromIpv6(
          Uri.parseIPv6Address('2001:0000::ffff:ffff'),
        ),
        [0, 0, 0, 0],
      );
      // Non-Teredo 2001:: addresses (e.g. 2001:db8::1) do NOT match Teredo.
      expect(
        extractMiniAppEmbeddedIpv4FromIpv6(Uri.parseIPv6Address('2001:db8::1')),
        isNull,
      );
    });
  });

  group('R43-A3: Cloud metadata, site-local, and transition prefix blocking', () {
    test('blocks Alibaba Cloud IMDS (100.100.100.200) across standard, legacy, and IPv6-embedded forms', () {
      expect(isMiniAppLinkLocalIpv4Bytes(const [100, 100, 100, 200]), isTrue);

      const alibabaHosts = <String>[
        '100.100.100.200',
        '100.100.25800', // 25800 = (100 << 8) + 200
        '0144.0144.0144.0310', // octal
        '0x646464c8', // hex
        '1684301000', // single 32-bit decimal
        '::ffff:100.100.100.200',
        '::ffff:0:100.100.100.200',
        '::100.100.100.200',
        '64:ff9b::100.100.100.200',
        '64:ff9b:1:42::100.100.100.200',
        '2002:6464:64c8::1',
        '2001:0::9b9b:9b37',
      ];
      for (final host in alibabaHosts) {
        expect(
          isMiniAppCloudMetadataOrLinkLocalHost(host),
          isTrue,
          reason: 'Expected Alibaba IMDS host "$host" to be blocked as metadata/link-local',
        );
        expect(
          isMiniAppRestrictedHost(host),
          isTrue,
          reason: 'Expected Alibaba IMDS host "$host" to be restricted',
        );
      }
    });

    test('blocks AWS IPv6 IMDS (fd00:ec2::254) and cloud metadata hostname aliases', () {
      expect(
        isMiniAppLinkLocalIpv6Bytes(Uri.parseIPv6Address('fd00:ec2::254')),
        isTrue,
      );

      const metadataHosts = <String>[
        'fd00:ec2::254',
        '[fd00:ec2::254]',
        'FD00:0EC2:0000:0000:0000:0000:0000:0254',
        '[fd00:ec2::254%eth0]',
        'instance-data',
        'INSTANCE-DATA.',
        'latest.instance-data',
        'instance-data.ec2.internal',
        'sub.instance-data.ec2.internal.',
        'metadata.azure.internal',
        'METADATA.AZURE.INTERNAL.',
        'sub.metadata.azure.internal',
        'metadata.tencentyun.com',
        'sub.metadata.tencentyun.com.',
      ];
      for (final host in metadataHosts) {
        expect(
          isMiniAppCloudMetadataOrLinkLocalHost(host),
          isTrue,
          reason: 'Expected metadata host "$host" to be blocked',
        );
        expect(
          isMiniAppRestrictedHost(host),
          isTrue,
          reason: 'Expected metadata host "$host" to be restricted',
        );
      }
    });

    test('blocks deprecated IPv6 site-local range (fec0::/10)', () {
      const siteLocalHosts = <String>[
        'fec0::',
        'fec0::1',
        '[fec0::1]',
        'fed0:1234::1',
        'feff:ffff:ffff:ffff:ffff:ffff:ffff:ffff',
        'fec0::1%en0',
      ];
      for (final host in siteLocalHosts) {
        expect(
          isMiniAppLinkLocalIpv6Bytes(
            Uri.parseIPv6Address(normalizeMiniAppHostLiteral(host)),
          ),
          isTrue,
          reason: 'Expected site-local "$host" to be blocked by isMiniAppLinkLocalIpv6Bytes',
        );
        expect(
          isMiniAppCloudMetadataOrLinkLocalHost(host),
          isTrue,
          reason: 'Expected site-local "$host" to be blocked as link-local',
        );
        expect(
          isMiniAppRestrictedHost(host),
          isTrue,
          reason: 'Expected site-local "$host" to be restricted',
        );
      }
    });

    test('fails closed on 64:ff9b:1::/48, 2002::/16, and 2001:0000::/32 even with public IPv4', () {
      const failClosedHosts = <String>[
        // NAT64 local-use /48 with non-zero subnet bits and public/private/loopback payloads
        '64:ff9b:1:1::93.184.216.34',
        '64:ff9b:1:abcd::127.0.0.1',
        '64:ff9b:1:abcd:ef01::169.254.169.254',
        '64:ff9b:1:ffff::1',
        // 6to4 (2002::/16)
        '2002:7f00:0001::1',
        '2002:a9fe:a9fe::1',
        '2002:5db8:d822::1',
        '[2002:0101:0101::1]',
        // Teredo (2001:0000::/32)
        '2001:0000:4136:e378:8000:63bf:80ff:fffe',
        '2001:0000::5601:5601',
        '2001:0000:4136:e378:8000:63bf:a247:27dd', // embeds public 93.184.216.34
        '[2001:0::1]',
      ];
      for (final host in failClosedHosts) {
        expect(
          isMiniAppCloudMetadataOrLinkLocalHost(host),
          isTrue,
          reason: 'Expected transition/local-NAT64 "$host" to fail closed',
        );
        expect(
          isMiniAppRestrictedHost(host),
          isTrue,
          reason: 'Expected transition/local-NAT64 "$host" to be restricted',
        );
      }

      // Loopback & unspecified classification still works for embedded payloads.
      expect(
        isMiniAppLoopbackIpv6Bytes(
          Uri.parseIPv6Address('64:ff9b:1:1234::127.0.0.1'),
        ),
        isTrue,
      );
      expect(
        isMiniAppLoopbackIpv6Bytes(Uri.parseIPv6Address('2002:7f00:0001::1')),
        isTrue,
      );
      expect(
        isMiniAppLoopbackIpv6Bytes(
          Uri.parseIPv6Address('2001:0000:4136:e378:8000:63bf:80ff:fffe'),
        ),
        isTrue,
      );
      expect(
        isMiniAppUnspecifiedIpv6Bytes(
          Uri.parseIPv6Address('2001:0000::ffff:ffff'),
        ),
        isTrue,
      );
    });

    test('blocks restricted IPv4-translated (::ffff:0:0:0/96) and allows public/LAN payloads', () {
      const blockedTranslated = <String>[
        '::ffff:0:127.0.0.1',
        '[::ffff:0:127.0.0.1]',
        '::ffff:0:7f00:1',
        '::ffff:0:169.254.169.254',
        '::ffff:0:a9fe:a9fe',
        '::ffff:0:100.100.100.200',
        '::ffff:0:0.0.0.0',
      ];
      for (final host in blockedTranslated) {
        expect(
          isMiniAppRestrictedHost(host),
          isTrue,
          reason: 'Expected IPv4-translated "$host" to be blocked',
        );
      }
      expect(
        isMiniAppLoopbackIpv6Bytes(Uri.parseIPv6Address('::ffff:0:127.0.0.1')),
        isTrue,
      );
      expect(
        isMiniAppUnspecifiedIpv6Bytes(Uri.parseIPv6Address('::ffff:0:0.0.0.0')),
        isTrue,
      );

      // Public and normal LAN IPv4-translated addresses remain allowed.
      expect(isMiniAppRestrictedHost('::ffff:0:93.184.216.34'), isFalse);
      expect(isMiniAppRestrictedHost('::ffff:0:192.168.1.10'), isFalse);
    });
  });

  group('R43-A3: LAN & public address compatibility regression', () {
    test('preserves compatibility with normal LAN and public addresses', () {
      const allowedHosts = <String>[
        // Standard RFC 1918 LAN addresses used by Mini-Apps
        '192.168.1.1',
        '192.168.0.100',
        '10.0.0.1',
        '10.255.255.254',
        '172.16.0.1',
        '172.31.255.254',
        // Non-IMDS addresses in 100.64.0.0/10 CGNAT range
        '100.64.0.1',
        '100.100.100.1',
        '100.100.100.201',
        // Normal IPv6 ULA LAN (non-AWS IMDS)
        'fd00::1',
        'fd00:ec2::1',
        'fd00:ec2::253',
        'fd12:3456:789a::1',
        'fc00::1',
        // Normal public IPv4 / IPv6 / well-known NAT64
        '93.184.216.34',
        '1.1.1.1',
        '2001:db8::1',
        '2606:2800:220:1:248:1893:25c8:1946',
        '::ffff:192.168.1.1',
        '::ffff:93.184.216.34',
        '64:ff9b::93.184.216.34',
        // Public domains with similar substrings
        'example.com',
        'metadata.example.com',
        'instance-data.example.com',
        'azure.internal.example.com',
        'tencentyun.com',
      ];

      for (final host in allowedHosts) {
        expect(
          isMiniAppCloudMetadataOrLinkLocalHost(host),
          isFalse,
          reason: 'Expected "$host" NOT to be flagged as cloud metadata/link-local',
        );
        expect(
          isMiniAppRestrictedHost(host),
          isFalse,
          reason: 'Expected "$host" to remain allowed',
        );
      }
    });
  });

  group('R43-A3: End-to-end enforcement across WebView, Importer, and IO helpers', () {
    const r43BlockedUrls = <String>[
      'http://100.100.100.200/latest/meta-data/',
      'http://0x646464c8/latest/meta-data/',
      'http://[fd00:ec2::254]/latest/meta-data/',
      'http://instance-data/latest/meta-data/',
      'http://metadata.azure.internal/metadata/instance',
      'http://[fec0::1]/secret',
      'http://[::ffff:0:127.0.0.1]/secret',
      'http://[::ffff:0:169.254.169.254]/meta',
      'http://[64:ff9b:1:abcd::127.0.0.1]/secret',
      'http://[64:ff9b:1:abcd::93.184.216.34]/tunnel',
      'http://[2002:7f00:0001::1]/secret',
      'http://[2002:a9fe:a9fe::1]/meta',
      'http://[2001:0000:4136:e378:8000:63bf:80ff:fffe]/secret',
      'http://[2001:0000::5601:5601]/meta',
    ];

    test('GbScriptingWebViewSession and ScriptingPackageImporter reject all R43 bypass URLs', () {
      for (final url in r43BlockedUrls) {
        expect(
          GbScriptingWebViewSession.isAllowedNavigationUrl(url),
          isFalse,
          reason: 'WebView navigation should block "$url"',
        );
        final httpsUrl = url.replaceFirst('http://', 'https://');
        expect(
          ScriptingPackageImporter.acceptsDownload(httpsUrl),
          isFalse,
          reason: 'Package importer should block "$httpsUrl"',
        );
      }
    });

    test('mini_app_io_io blocks R43 bypass literals and DNS-resolved addresses', () {
      final externalUri = Uri.parse('https://api.example.com/v1');

      for (final raw in r43BlockedUrls) {
        final uri = Uri.parse(raw);
        expect(
          () => validateMiniAppInitialTarget(targetUri: uri, blockLoopback: true),
          throwsA(isA<StateError>()),
          reason: 'validateMiniAppInitialTarget should block "$raw"',
        );
        expect(
          () => validateMiniAppHttpRedirectTarget(
            initialUri: externalUri,
            targetUri: uri,
          ),
          throwsA(isA<StateError>()),
          reason: 'validateMiniAppHttpRedirectTarget should block "$raw"',
        );
      }

      for (final ip in <String>[
        '100.100.100.200',
        'fd00:ec2::254',
        'fec0::1',
        '::ffff:0:169.254.169.254',
        '64:ff9b:1:1234::93.184.216.34',
        '2002:a9fe:a9fe::1',
        '2001:0000::5601:5601',
      ]) {
        final addr = InternetAddress(ip);
        expect(
          isMiniAppLinkLocalAddress(addr),
          isTrue,
          reason: 'Expected DNS-resolved $ip to be classified as link-local/metadata',
        );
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
        '::ffff:0:127.0.0.1',
        '64:ff9b:1:1234::127.0.0.1',
        '2002:7f00:0001::1',
        '2001:0000:4136:e378:8000:63bf:80ff:fffe',
      ]) {
        final addr = InternetAddress(ip);
        expect(
          isMiniAppLoopbackAddress(addr),
          isTrue,
          reason: 'Expected DNS-resolved $ip to be classified as loopback',
        );
      }

      // Normal LAN target remains allowed when blockLoopback=false.
      expect(
        () => validateMiniAppInitialTarget(
          targetUri: Uri.parse('http://192.168.1.50:8080/api'),
          blockLoopback: false,
          resolvedTargetAddresses: [InternetAddress('192.168.1.50')],
        ),
        returnsNormally,
      );
    });
  });
}
