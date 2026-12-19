import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:shared_preferences/shared_preferences.dart';

GbMiniAppPackage _makePkg(String id) {
  return GbMiniAppPackage(
    id: id,
    name: id,
    runtimeKind: GbMiniAppRuntimeKind.scripting,
    initialPage: 'index',
    pages: const {},
    entryFile: 'index.tsx',
    files: const <String, String>{
      'index.tsx': 'export default function App() { return null; }',
    },
  );
}

Future<void> _cleanupSandbox(MiniAppHostBridge bridge) async {
  bridge.dispose();
  final dir = Directory(bridge.sandbox.rootPath);
  if (dir.existsSync()) {
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  }
}

String _b64UrlNoPad(Uint8List bytes) =>
    base64Url.encode(bytes).replaceAll('=', '');

String _forgeJwtToken({
  required Map<String, Object?> header,
  required Map<String, Object?> payload,
  required String secret,
}) {
  final hSeg = _b64UrlNoPad(Uint8List.fromList(utf8.encode(jsonEncode(header))));
  final pSeg = _b64UrlNoPad(Uint8List.fromList(utf8.encode(jsonEncode(payload))));
  final sig = MiniAppCrypto.hmacSha256(
    Uint8List.fromList(utf8.encode(secret)),
    Uint8List.fromList(utf8.encode('$hSeg.$pSeg')),
  );
  return '$hSeg.$pSeg.${_b64UrlNoPad(sig)}';
}

/// Builds a minimal valid ZIP file with a single deflate-compressed (method 8)
/// entry so we can test the 32 MiB Zip-Bomb limit in milliseconds using ~35 KB
/// of compressed payload.
Uint8List _buildDeflateZipSingleEntry(String name, Uint8List uncompressed) {
  final nameBytes = Uint8List.fromList(utf8.encode(name));
  final compressed = Uint8List.fromList(ZLibCodec(raw: true).encode(uncompressed));
  final crc = _crc32(uncompressed);

  final out = BytesBuilder(copy: false);
  // Local file header
  out.add(_u32(0x04034b50));
  out.add(_u16(20)); // version needed
  out.add(_u16(0)); // flags
  out.add(_u16(8)); // deflate
  out.add(_u16(0)); // mod time
  out.add(_u16(0)); // mod date
  out.add(_u32(crc));
  out.add(_u32(compressed.length));
  out.add(_u32(uncompressed.length));
  out.add(_u16(nameBytes.length));
  out.add(_u16(0)); // extra len
  out.add(nameBytes);
  out.add(compressed);

  final cdOffset = out.length;
  // Central directory header
  out.add(_u32(0x02014b50));
  out.add(_u16(20)); // version made by
  out.add(_u16(20)); // version needed
  out.add(_u16(0)); // flags
  out.add(_u16(8)); // deflate
  out.add(_u16(0)); // mod time
  out.add(_u16(0)); // mod date
  out.add(_u32(crc));
  out.add(_u32(compressed.length));
  out.add(_u32(uncompressed.length));
  out.add(_u16(nameBytes.length));
  out.add(_u16(0)); // extra len
  out.add(_u16(0)); // comment len
  out.add(_u16(0)); // disk start
  out.add(_u16(0)); // internal attrs
  out.add(_u32(0)); // external attrs
  out.add(_u32(0)); // local header offset
  out.add(nameBytes);

  final cdSize = out.length - cdOffset;
  // End of central directory
  out.add(_u32(0x06054b50));
  out.add(_u16(0));
  out.add(_u16(0));
  out.add(_u16(1));
  out.add(_u16(1));
  out.add(_u32(cdSize));
  out.add(_u32(cdOffset));
  out.add(_u16(0));
  return out.toBytes();
}

Uint8List _u16(int v) => Uint8List.fromList([v & 0xFF, (v >> 8) & 0xFF]);

Uint8List _u32(int v) => Uint8List.fromList([
      v & 0xFF,
      (v >> 8) & 0xFF,
      (v >> 16) & 0xFF,
      (v >> 24) & 0xFF,
    ]);

int _crc32(Uint8List bytes) {
  var crc = 0xFFFFFFFF;
  for (final b in bytes) {
    crc ^= b;
    for (var i = 0; i < 8; i++) {
      if ((crc & 1) != 0) {
        crc = (crc >>> 1) ^ 0xEDB88320;
      } else {
        crc = crc >>> 1;
      }
    }
  }
  return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}

({MiniAppHostBridge bridge, ScriptingEngine engine, Map<String, Object?> bindings})
    _createRuntime(String tag) {
  final appId = 'r33_a1_${tag}_${DateTime.now().microsecondsSinceEpoch}';
  final bridge = MiniAppHostBridge(
    package: _makePkg(appId),
    persistKv: false,
    permissionOverrideForTest: (_, __) async => true,
  );
  addTearDown(() => _cleanupSandbox(bridge));
  final engine = ScriptingEngine(
    files: bridge.package.files,
    entryFile: bridge.package.entryFile,
    hostBindingsBuilder: bridge.buildBindings,
  );
  addTearDown(engine.dispose);
  final bindings = bridge.buildBindings(engine);
  return (bridge: bridge, engine: engine, bindings: bindings);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GbMiniAppPermissionManager.instance.resetForTest();
  });

  group('R33-A1: _buildJwtApi security hardening', () {
    test('rejects none, empty, null, and non-HS256 algorithms in ctor, sign, and verify', () {
      final rt = _createRuntime('jwt_alg');
      final jwtClass = rt.bindings['JWT']! as Map<String, Object?>;
      final ctor = jwtClass['__ctor__']! as ScriptingCallable;

      for (final badAlg in <Object?>['none', 'NONE', '', '   ', null, 'RS256', 'HS512', 'ES256']) {
        expect(
          () => ctor.callSync([<String, Object?>{'algorithm': badAlg, 'secret': 's3cr3t'}]),
          throwsA(isA<ArgumentError>()),
          reason: 'Constructor should reject algorithm=$badAlg',
        );
      }

      final jwt = ctor.callSync([const <String, Object?>{'secret': 's3cr3t'}])! as Map<String, Object?>;
      final sign = jwt['sign']! as ScriptingCallable;
      final verify = jwt['verify']! as ScriptingCallable;

      for (final badAlg in <Object?>['none', 'NONE', '', null, 'RS256', 'HS384']) {
        expect(
          () => sign.callSync([const <String, Object?>{'sub': 'u1'}, <String, Object?>{'algorithm': badAlg}]),
          throwsA(isA<ArgumentError>()),
          reason: 'sign() should reject algorithm=$badAlg',
        );
      }

      // Algorithm confusion: forged tokens with alg=none / alg=RS256 / missing alg
      // even when signed with the exact same HMAC secret must be rejected.
      for (final badHeader in <Map<String, Object?>>[
        const {'alg': 'none', 'typ': 'JWT'},
        const {'alg': 'NONE', 'typ': 'JWT'},
        const {'alg': 'RS256', 'typ': 'JWT'},
        const {'alg': '', 'typ': 'JWT'},
        const {'typ': 'JWT'},
      ]) {
        final forged = _forgeJwtToken(
          header: badHeader,
          payload: const {'sub': 'admin'},
          secret: 's3cr3t',
        );
        expect(
          () => verify.callSync([forged]),
          throwsA(isA<StateError>()),
          reason: 'verify() must reject forged header=$badHeader',
        );
      }

      // Verify option algorithm override must also reject non-HS256.
      final validToken = sign.callSync([const <String, Object?>{'sub': 'u1'}])! as String;
      expect(
        () => verify.callSync([validToken, const <String, Object?>{'algorithm': 'none'}]),
        throwsA(isA<StateError>()),
      );
    });

    test('rejects empty secret on sign and verify', () {
      final rt = _createRuntime('jwt_secret');
      final jwtClass = rt.bindings['JWT']! as Map<String, Object?>;
      final ctor = jwtClass['__ctor__']! as ScriptingCallable;

      final jwtNoSecret = ctor.callSync(const [])! as Map<String, Object?>;
      final sign = jwtNoSecret['sign']! as ScriptingCallable;
      final verify = jwtNoSecret['verify']! as ScriptingCallable;

      expect(
        () => sign.callSync([const <String, Object?>{'sub': 'u1'}]),
        throwsA(isA<ArgumentError>()),
      );
      expect(
        () => sign.callSync([const <String, Object?>{'sub': 'u1'}, const <String, Object?>{'secret': ''}]),
        throwsA(isA<ArgumentError>()),
      );

      final valid = sign.callSync([
        const <String, Object?>{'sub': 'u1'},
        const <String, Object?>{'secret': 'strong-key'},
      ])! as String;

      expect(
        () => verify.callSync([valid]),
        throwsA(isA<ArgumentError>()),
      );
      expect(
        () => verify.callSync([valid, const <String, Object?>{'secret': ''}]),
        throwsA(isA<ArgumentError>()),
      );
      final verified = verify.callSync([
        valid,
        const <String, Object?>{'secret': 'strong-key'},
      ])! as Map<String, Object?>;
      expect(verified['sub'], 'u1');
    });

    test('verifies signature in constant time and rejects tampered tokens', () {
      final rt = _createRuntime('jwt_sig');
      final jwtClass = rt.bindings['JWT']! as Map<String, Object?>;
      final ctor = jwtClass['__ctor__']! as ScriptingCallable;
      final jwt = ctor.callSync([const <String, Object?>{'secret': 'key-123456'}])! as Map<String, Object?>;
      final sign = jwt['sign']! as ScriptingCallable;
      final verify = jwt['verify']! as ScriptingCallable;

      final token = sign.callSync([const <String, Object?>{'sub': 'alice', 'role': 'user'}])! as String;
      final parts = token.split('.');
      expect(parts.length, 3);

      // Tamper signature last char
      final last = parts[2][parts[2].length - 1];
      final flipped = last == 'A' ? 'B' : 'A';
      final tamperedSig = '${parts[0]}.${parts[1]}.${parts[2].substring(0, parts[2].length - 1)}$flipped';
      expect(() => verify.callSync([tamperedSig]), throwsA(isA<StateError>()));

      // Wrong secret
      expect(
        () => verify.callSync([token, const <String, Object?>{'secret': 'wrong-key'}]),
        throwsA(isA<StateError>()),
      );

      // Valid round-trip
      final payload = verify.callSync([token])! as Map<String, Object?>;
      expect(payload['sub'], 'alice');
      expect(payload['role'], 'user');
    });

    test('enforces nbf and finite exp/expiresIn checks without .toInt() crashes', () {
      final rt = _createRuntime('jwt_time');
      final jwtClass = rt.bindings['JWT']! as Map<String, Object?>;
      final ctor = jwtClass['__ctor__']! as ScriptingCallable;
      final jwt = ctor.callSync([const <String, Object?>{'secret': 'time-secret'}])! as Map<String, Object?>;
      final sign = jwt['sign']! as ScriptingCallable;
      final verify = jwt['verify']! as ScriptingCallable;

      // Non-finite expiresIn / exp / nbf on sign must throw ArgumentError (not UnsupportedError)
      for (final badNum in <double>[double.nan, double.infinity, double.negativeInfinity]) {
        expect(
          () => sign.callSync([const <String, Object?>{'sub': 'u1'}, <String, Object?>{'expiresIn': badNum}]),
          throwsA(isA<ArgumentError>()),
        );
        expect(
          () => sign.callSync([<String, Object?>{'sub': 'u1', 'exp': badNum}]),
          throwsA(isA<ArgumentError>()),
        );
        expect(
          () => sign.callSync([<String, Object?>{'sub': 'u1', 'nbf': badNum}]),
          throwsA(isA<ArgumentError>()),
        );
      }

      final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;

      // Future nbf must be rejected
      final futureNbf = sign.callSync([<String, Object?>{'sub': 'u1', 'nbf': nowSec + 3600}])! as String;
      expect(() => verify.callSync([futureNbf]), throwsA(isA<StateError>()));

      // Past nbf + future exp must succeed
      final active = sign.callSync([
        <String, Object?>{'sub': 'u1', 'nbf': nowSec - 60},
        const <String, Object?>{'expiresIn': 300},
      ])! as String;
      final verified = verify.callSync([active])! as Map<String, Object?>;
      expect(verified['sub'], 'u1');

      // Expired exp must be rejected
      final expired = sign.callSync([
        const <String, Object?>{'sub': 'u1'},
        const <String, Object?>{'expiresIn': -10},
      ])! as String;
      expect(() => verify.callSync([expired]), throwsA(isA<StateError>()));

      // Non-numeric / malformed exp or nbf in forged token must throw StateError
      final badExpToken = _forgeJwtToken(
        header: const {'alg': 'HS256', 'typ': 'JWT'},
        payload: const {'sub': 'u1', 'exp': 'not-a-number'},
        secret: 'time-secret',
      );
      expect(() => verify.callSync([badExpToken]), throwsA(isA<StateError>()));

      final badNbfToken = _forgeJwtToken(
        header: const {'alg': 'HS256', 'typ': 'JWT'},
        payload: const {'sub': 'u1', 'nbf': 'not-a-number'},
        secret: 'time-secret',
      );
      expect(() => verify.callSync([badNbfToken]), throwsA(isA<StateError>()));
    });

    test('decodeParts throws FormatException (never TypeError) for non-Map JSON', () {
      final rt = _createRuntime('jwt_decode');
      final jwtClass = rt.bindings['JWT']! as Map<String, Object?>;
      final decode = jwtClass['decode']! as ScriptingCallable;

      final arrSeg = _b64UrlNoPad(Uint8List.fromList(utf8.encode('[1,2,3]')));
      final objSeg = _b64UrlNoPad(Uint8List.fromList(utf8.encode('{"alg":"HS256"}')));
      final numSeg = _b64UrlNoPad(Uint8List.fromList(utf8.encode('42')));
      final nullSeg = _b64UrlNoPad(Uint8List.fromList(utf8.encode('null')));

      expect(() => decode.callSync(['$arrSeg.$objSeg.sig']), throwsA(isA<FormatException>()));
      expect(() => decode.callSync(['$objSeg.$arrSeg.sig']), throwsA(isA<FormatException>()));
      expect(() => decode.callSync(['$objSeg.$numSeg.sig']), throwsA(isA<FormatException>()));
      expect(() => decode.callSync(['$nullSeg.$objSeg.sig']), throwsA(isA<FormatException>()));
      expect(() => decode.callSync(['only-one-part']), throwsA(isA<FormatException>()));
      expect(() => decode.callSync(['a.b.c.d']), throwsA(isA<FormatException>()));
    });
  });

  group('R33-A1: _buildZipApi and _buildArchiveApi safety', () {
    test('Zip.archive rejects traversal, absolute paths, and control characters', () {
      final rt = _createRuntime('zip_archive_paths');
      final zipApi = rt.bindings['Zip']! as Map<String, Object?>;
      final archiveFn = zipApi['archive']! as ScriptingCallable;
      final extractFn = zipApi['extract']! as ScriptingCallable;

      for (final badPath in const <String>[
        '../escape.txt',
        'dir/../../escape.txt',
        r'dir\..\escape.txt',
        '/etc/passwd',
        r'\windows\system32\cmd.exe',
        r'C:\evil.txt',
        'bad\x00name.txt',
        'bad\nname.txt',
        'bad\rname.txt',
        'bad\x1fname.txt',
        '',
        '   ',
      ]) {
        expect(
          () => archiveFn.callSync([<String, Object?>{badPath: 'payload'}]),
          throwsA(isA<ArgumentError>()),
          reason: 'Zip.archive must reject "$badPath"',
        );
      }

      final archived = archiveFn.callSync([
        const <String, Object?>{
          'hello.txt': 'GrassBag',
          'nested/meta.json': '{"ok":true}',
        },
      ]);
      final extracted = extractFn.callSync([archived])! as Map<String, Object?>;
      expect(extracted['hello.txt'], 'GrassBag');
      expect(extracted['nested/meta.json'], '{"ok":true}');
    });

    test('Zip.extract enforces cumulative 32 MiB Zip-Bomb limit', () {
      final rt = _createRuntime('zip_bomb');
      final zipApi = rt.bindings['Zip']! as Map<String, Object?>;
      final archiveFn = zipApi['archive']! as ScriptingCallable;
      final extractFn = zipApi['extract']! as ScriptingCallable;

      // 33 MiB of zeros compresses to ~33 KB with raw deflate, testing the real 32 MiB cap fast.
      final bombBytes = _buildDeflateZipSingleEntry('bomb.txt', Uint8List(33 * 1024 * 1024));
      expect(
        () => extractFn.callSync([ScriptingEngine.createJsUint8Array(bombBytes)]),
        throwsA(isA<StateError>()),
      );

      // Multi-entry cumulative cap test via maxTotalBytes option
      final multiZip = archiveFn.callSync([
        <String, Object?>{
          'a.txt': 'A' * 600,
          'b.txt': 'B' * 600,
        },
      ]);
      expect(
        () => extractFn.callSync([multiZip, const <String, Object?>{'maxTotalBytes': 1000}]),
        throwsA(isA<StateError>()),
      );
      final okMulti = extractFn.callSync([multiZip, const <String, Object?>{'maxTotalBytes': 2000}])!
          as Map<String, Object?>;
      expect(okMulti['a.txt'], 'A' * 600);
      expect(okMulti['b.txt'], 'B' * 600);
    });

    test('Archive.createZip and Archive.extractZip pack and unpack inside sandbox', () async {
      final rt = _createRuntime('archive_roundtrip');
      final archiveApi = rt.bindings['Archive']! as Map<String, Object?>;
      final createZip = archiveApi['createZip']! as ScriptingCallable;
      final extractZip = archiveApi['extractZip']! as ScriptingCallable;

      await rt.bridge.sandbox.writeAsString('Documents/src_dir/hello.txt', 'hello world');
      await rt.bridge.sandbox.writeAsString('Documents/src_dir/sub/data.json', '{"v":1}');

      final createRes = await createZip.callAsync([
        const <String, Object?>{
          'source': 'Documents/src_dir',
          'destination': 'Documents/out.zip',
        },
      ]) as Map<String, Object?>;
      expect(createRes['ok'], isTrue);
      expect(createRes['entryCount'], 2);
      expect(await rt.bridge.sandbox.exists('Documents/out.zip'), isTrue);

      final extractRes = await extractZip.callAsync([
        const <String, Object?>{
          'sourcePath': 'Documents/out.zip',
          'destPath': 'Documents/unpacked',
        },
      ]) as Map<String, Object?>;
      expect(extractRes['ok'], isTrue);
      expect(extractRes['extractedCount'], 2);
      expect(
        await rt.bridge.sandbox.readAsString('Documents/unpacked/hello.txt'),
        'hello world',
      );
      expect(
        await rt.bridge.sandbox.readAsString('Documents/unpacked/sub/data.json'),
        '{"v":1}',
      );
    });

    test('Archive.createZip / extractZip reject missing sources and sandbox escapes', () async {
      final rt = _createRuntime('archive_security');
      final archiveApi = rt.bindings['Archive']! as Map<String, Object?>;
      final createZip = archiveApi['createZip']! as ScriptingCallable;
      final extractZip = archiveApi['extractZip']! as ScriptingCallable;

      // Missing source must throw (never silently return ok: true)
      await expectLater(
        createZip.callAsync([
          const <String, Object?>{'source': 'Documents/missing', 'destination': 'Documents/a.zip'},
        ]),
        throwsA(isA<StateError>()),
      );
      await expectLater(
        extractZip.callAsync([
          const <String, Object?>{'source': 'Documents/missing.zip', 'destination': 'Documents/out'},
        ]),
        throwsA(isA<StateError>()),
      );

      // Sandbox traversal / absolute outside path must throw ArgumentError
      await expectLater(
        createZip.callAsync([
          const <String, Object?>{'source': '../outside', 'destination': 'Documents/a.zip'},
        ]),
        throwsA(isA<ArgumentError>()),
      );
      await expectLater(
        extractZip.callAsync([
          const <String, Object?>{'source': 'Documents/a.zip', 'destination': '/etc/evil'},
        ]),
        throwsA(isA<ArgumentError>()),
      );

      // Zip-Bomb inside sandbox must be rejected by Archive.extractZip
      final bombBytes = _buildDeflateZipSingleEntry('bomb.txt', Uint8List(33 * 1024 * 1024));
      await rt.bridge.sandbox.writeAsBytes('Documents/bomb.zip', bombBytes);
      await expectLater(
        extractZip.callAsync([
          const <String, Object?>{'source': 'Documents/bomb.zip', 'destination': 'Documents/bomb_out'},
        ]),
        throwsA(isA<StateError>()),
      );
    });

    test('Archive.openForMode(...).extractTo returns false on missing entry or empty dest', () async {
      final rt = _createRuntime('archive_open');
      final archiveApi = rt.bindings['Archive']! as Map<String, Object?>;
      final openForMode = archiveApi['openForMode']! as ScriptingCallable;

      final zipBytes = ScriptingPackageImporter.buildStoredZip(<String, Uint8List>{
        'notes.txt': Uint8List.fromList(utf8.encode('secret note')),
      });
      await rt.bridge.sandbox.writeAsBytes('Documents/sample.zip', zipBytes);

      final handle = openForMode.callSync(['Documents/sample.zip', 'read'])! as Map<String, Object?>;
      final extractTo = handle['extractTo']! as ScriptingCallable;

      // Missing entry -> false
      expect(await extractTo.callAsync(['does_not_exist.txt', 'Documents/out.txt']), isFalse);
      expect(await rt.bridge.sandbox.exists('Documents/out.txt'), isFalse);

      // Empty dest -> false
      expect(await extractTo.callAsync(['notes.txt', '']), isFalse);
      expect(await extractTo.callAsync(['notes.txt', '   ']), isFalse);

      // Sandbox escape dest -> ArgumentError
      await expectLater(
        extractTo.callAsync(['notes.txt', '../outside.txt']),
        throwsA(isA<ArgumentError>()),
      );

      // Valid entry + valid dest -> true and content written
      expect(await extractTo.callAsync(['notes.txt', 'Documents/extracted_notes.txt']), isTrue);
      expect(
        await rt.bridge.sandbox.readAsString('Documents/extracted_notes.txt'),
        'secret note',
      );
    });
  });

  group('R33-A1: _toSafeInt guards against NaN/Infinity crashes', () {
    test('Data.slice, Crypto.randomBytes, DateFormatter, DateComponents, EditorController, Thread.sleep handle NaN/Infinity safely', () async {
      final rt = _createRuntime('safe_int');

      // Data.slice
      final dataApi = rt.bindings['Data']! as Map<String, Object?>;
      final fromStr = dataApi['fromRawString']! as ScriptingCallable;
      final dataObj = fromStr.callSync(['abcdef'])! as Map<String, Object?>;
      final slice = dataObj['slice']! as ScriptingCallable;
      final sliced = slice.callSync([double.nan, double.infinity])! as Map<String, Object?>;
      expect((sliced['toRawString']! as ScriptingCallable).callSync(const []), 'abcdef');

      // Crypto.randomBytes
      final cryptoApi = rt.bindings['Crypto']! as Map<String, Object?>;
      final randomBytes = cryptoApi['randomBytes']! as ScriptingCallable;
      final randNan = randomBytes.callSync([double.nan])! as List<Object?>;
      final randInf = randomBytes.callSync([double.infinity])! as List<Object?>;
      expect(randNan.length, 16);
      expect(randInf.length, 16);

      // DateFormatter & DateComponents
      final dfClass = rt.bindings['DateFormatter']! as Map<String, Object?>;
      final df = (dfClass['__ctor__']! as ScriptingCallable).callSync(const [])! as Map<String, Object?>;
      final dfString = df['string']! as ScriptingCallable;
      expect(dfString.callSync([double.nan]), isA<String>());
      expect(dfString.callSync([double.infinity]), isA<String>());

      final dcClass = rt.bindings['DateComponents']! as Map<String, Object?>;
      final dc = (dcClass['__ctor__']! as ScriptingCallable).callSync([
        const <String, Object?>{'year': double.nan, 'month': double.infinity, 'day': double.negativeInfinity},
      ])! as Map<String, Object?>;
      expect(dc['year'], isA<int>());

      // EditorController
      final editorClass = rt.bindings['EditorController']! as Map<String, Object?>;
      final editor = (editorClass['__ctor__']! as ScriptingCallable).callSync(['hello world'])!
          as Map<String, Object?>;
      (editor['setSelection']! as ScriptingCallable).callSync([double.nan, double.infinity]);
      expect(await (editor['getSelectedText']! as ScriptingCallable).callAsync(const []), '');

      // Thread.sleep with NaN / Infinity falls back to 0ms instead of crashing
      final threadApi = rt.bindings['Thread']! as Map<String, Object?>;
      final sleepFn = threadApi['sleep']! as ScriptingCallable;
      await sleepFn.callAsync([double.nan]);
      await sleepFn.callAsync([double.infinity]);
    });
  });
}
