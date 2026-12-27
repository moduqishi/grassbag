import 'dart:convert';
import 'dart:typed_data';

import 'package:hermes_client/hermes_client.dart';
import 'package:test/test.dart';

void main() {
  group('Pure-Dart Crypto & RFC 7636 PKCE Vectors', () {
    test('matches official NIST FIPS 180-4 SHA-256 test vectors', () {
      expect(
        sha256Hex(Uint8List(0)),
        'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
      );
      expect(
        sha256Hex(Uint8List.fromList(utf8.encode('abc'))),
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
      );
      expect(
        sha256Hex(Uint8List.fromList(
          utf8.encode('abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq'),
        )),
        '248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1',
      );
    });

    test('matches RFC 7636 Appendix B PKCE S256 official test vector', () {
      const verifier = 'dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk';
      const expectedChallenge = 'E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM';
      expect(computePkceS256Challenge(verifier), expectedChallenge);
    });

    test('normalizes SHA-256 TLS fingerprints and performs constant-time comparison', () {
      const raw = 'sha256:AB:CD:ef:01:23:45';
      expect(normalizeSha256Fingerprint(raw), 'abcdef012345');
      expect(constantTimeEquals('abcdef', 'abcdef'), isTrue);
      expect(constantTimeEquals('abcdef', 'abcdeg'), isFalse);
      expect(constantTimeEquals('abc', 'abcd'), isFalse);
    });
  });
}
