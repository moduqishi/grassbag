import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:shared_preferences/shared_preferences.dart';

GbMiniAppPackage _makePkg(
  String id, {
  Map<String, String> extraFiles = const <String, String>{},
}) {
  return GbMiniAppPackage(
    id: id,
    name: id,
    runtimeKind: GbMiniAppRuntimeKind.scripting,
    initialPage: 'index',
    pages: const {},
    entryFile: 'index.tsx',
    files: <String, String>{
      'index.tsx': 'export default function App() { return null; }',
      ...extraFiles,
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

({
  MiniAppHostBridge bridge,
  ScriptingEngine engine,
  Map<String, Object?> bindings,
  String appId,
}) _createRuntime(
  String tag, {
  Future<bool> Function(GbMiniAppPermission perm, String? reason)? permissionOverride,
  bool persistKv = false,
  bool Function()? stillInstalled,
  Map<String, String> extraFiles = const <String, String>{},
}) {
  final appId = 'r53_a1_${tag}_${DateTime.now().microsecondsSinceEpoch}';
  final bridge = MiniAppHostBridge(
    package: _makePkg(appId, extraFiles: extraFiles),
    persistKv: persistKv,
    stillInstalled: stillInstalled,
    permissionOverrideForTest: permissionOverride ?? (_, __) async => true,
  );
  addTearDown(() => _cleanupSandbox(bridge));
  final engine = ScriptingEngine(
    files: bridge.package.files,
    entryFile: bridge.package.entryFile,
    hostBindingsBuilder: bridge.buildBindings,
  );
  addTearDown(engine.dispose);
  final bindings = bridge.buildBindings(engine);
  return (bridge: bridge, engine: engine, bindings: bindings, appId: appId);
}

Uint8List _buildStoredZipManyEntries(int count) {
  final files = <String, Uint8List>{
    for (var i = 0; i < count; i++) 'f_$i.txt': Uint8List.fromList(const [0x61]),
  };
  return ScriptingPackageImporter.buildStoredZip(files);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GbMiniAppPermissionManager.instance.resetForTest();
    MiniAppHostBridge.clearSharedKvForTest();
  });

  group('1. PBKDF2 主线程同步死锁 DoS 防护 (R53-A1)', () {
    test('Crypto.pbkdf2 / pbkdf2Bytes 限制 iterations 与 keyLength 上限并拒绝非法大数', () {
      final rt = _createRuntime('pbkdf2_sync');
      final crypto = rt.bindings['Crypto']! as Map<String, Object?>;
      final pbkdf2 = crypto['pbkdf2']! as ScriptingCallable;
      final pbkdf2Bytes = crypto['pbkdf2Bytes']! as ScriptingCallable;

      // 合法调用正常通过
      final hex = pbkdf2.callSync(const ['password', 'salt', 10, 32, 'SHA-256'])! as String;
      expect(hex.length, 64);
      final bytes = pbkdf2Bytes.callSync(const ['password', 'salt', 10, 64, 'SHA-256'])! as List;
      expect(bytes.length, 64);

      // 超出 iterations 上限 (600,000) 或非法值必须立即抛错，不静默钳位死算
      final sw = Stopwatch()..start();
      for (final badIter in <Object?>[600001, 1000000000, 0, -5]) {
        expect(
          () => pbkdf2.callSync(['password', 'salt', badIter, 32, 'SHA-256']),
          throwsA(isA<RangeError>()),
          reason: 'Crypto.pbkdf2 should reject iterations=$badIter',
        );
        expect(
          () => pbkdf2Bytes.callSync(['password', 'salt', badIter, 32, 'SHA-256']),
          throwsA(isA<RangeError>()),
          reason: 'Crypto.pbkdf2Bytes should reject iterations=$badIter',
        );
      }
      for (final nonFinite in <Object?>[double.nan, double.infinity, double.negativeInfinity, 'abc']) {
        expect(
          () => pbkdf2.callSync(['password', 'salt', nonFinite, 32, 'SHA-256']),
          throwsA(isA<ArgumentError>()),
        );
      }
      // keyLength 超过 1024 字节或 <= 0 抛 RangeError
      for (final badLen in <Object?>[0, -1, 1025, 100000]) {
        expect(
          () => pbkdf2.callSync(['password', 'salt', 10, badLen, 'SHA-256']),
          throwsA(isA<RangeError>()),
        );
        expect(
          () => pbkdf2Bytes.callSync(['password', 'salt', 10, badLen, 'SHA-256']),
          throwsA(isA<RangeError>()),
        );
      }
      sw.stop();
      expect(sw.elapsedMilliseconds, lessThan(500));

      // 直接调用 MiniAppCrypto.pbkdf2 同样强制校验上限
      expect(
        () => MiniAppCrypto.pbkdf2(
          Uint8List.fromList(utf8.encode('p')),
          Uint8List.fromList(utf8.encode('s')),
          iterations: MiniAppCrypto.maxPbkdf2Iterations + 1,
        ),
        throwsA(isA<RangeError>()),
      );
      expect(
        () => MiniAppCrypto.pbkdf2(
          Uint8List.fromList(utf8.encode('p')),
          Uint8List.fromList(utf8.encode('s')),
          iterations: 1,
          keyLength: MiniAppCrypto.maxPbkdf2KeyBytes + 1,
        ),
        throwsA(isA<RangeError>()),
      );
    });

    test('subtle.deriveBits / subtle.deriveKey 拒绝超大 iterations 与超大派生长度', () async {
      final rt = _createRuntime('pbkdf2_subtle');
      final crypto = rt.bindings['Crypto']! as Map<String, Object?>;
      final subtle = crypto['subtle']! as Map<String, Object?>;
      final deriveBits = subtle['deriveBits']! as ScriptingCallable;
      final deriveKey = subtle['deriveKey']! as ScriptingCallable;

      final okBits = await deriveBits.callAsync([
        const <String, Object?>{'name': 'PBKDF2', 'salt': 'salt', 'iterations': 5, 'hash': 'SHA-256'},
        'password',
        256,
      ]) as Map<String, Object?>;
      expect((okBits['__gb_uint8__']! as List).length, 32);

      final okKey = await deriveKey.callAsync([
        const <String, Object?>{'name': 'PBKDF2', 'salt': 'salt', 'iterations': 5, 'hash': 'SHA-256'},
        'password',
        const <String, Object?>{'name': 'AES-GCM', 'length': 256},
        true,
        const <Object?>['encrypt'],
      ]) as Map<String, Object?>;
      expect(okKey['__gb_crypto_key__'], isA<Uint8List>());
      expect((okKey['__gb_crypto_key__']! as Uint8List).length, 32);

      await expectLater(
        () => deriveBits.callAsync([
          const <String, Object?>{'name': 'PBKDF2', 'salt': 'salt', 'iterations': 600001, 'hash': 'SHA-256'},
          'password',
          256,
        ]),
        throwsA(isA<RangeError>()),
      );
      await expectLater(
        () => deriveBits.callAsync([
          const <String, Object?>{'name': 'PBKDF2', 'salt': 'salt', 'iterations': 5, 'hash': 'SHA-256'},
          'password',
          8193,
        ]),
        throwsA(isA<RangeError>()),
      );
      await expectLater(
        () => deriveKey.callAsync([
          const <String, Object?>{'name': 'PBKDF2', 'salt': 'salt', 'iterations': 9999999, 'hash': 'SHA-256'},
          'password',
          const <String, Object?>{'name': 'AES-GCM', 'length': 256},
        ]),
        throwsA(isA<RangeError>()),
      );
      await expectLater(
        () => deriveKey.callAsync([
          const <String, Object?>{'name': 'PBKDF2', 'salt': 'salt', 'iterations': 5, 'hash': 'SHA-256'},
          'password',
          const <String, Object?>{'name': 'AES-GCM', 'length': 65536},
        ]),
        throwsA(isA<RangeError>()),
      );
    });
  });

  group('2. Crypto.getRandomValues 65536 字节上限防护 (R53-A1)', () {
    test('允许 <= 65536 字节，超限时抛出 QuotaExceededError/RangeError', () {
      final rt = _createRuntime('get_random_values');
      final crypto = rt.bindings['Crypto']! as Map<String, Object?>;
      final getRandomValues = crypto['getRandomValues']! as ScriptingCallable;

      // 边界值 0 与 65536 放行
      final empty = ScriptingEngine.createJsUint8Array(Uint8List(0));
      expect(getRandomValues.callSync([empty]), same(empty));

      final maxBuf = ScriptingEngine.createJsUint8Array(Uint8List(65536));
      final filled = getRandomValues.callSync([maxBuf])! as Map<String, Object?>;
      expect((filled['__gb_uint8__']! as List<int>).length, 65536);

      // 65537 字节的 Uint8Array 与普通 List 均被拒绝
      final overJs = ScriptingEngine.createJsUint8Array(Uint8List(65537));
      expect(
        () => getRandomValues.callSync([overJs]),
        throwsA(
          isA<RangeError>().having((e) => e.toString(), 'message', contains('QuotaExceededError')),
        ),
      );

      final overList = List<int>.filled(65537, 0);
      expect(
        () => getRandomValues.callSync([overList]),
        throwsA(
          isA<RangeError>().having((e) => e.toString(), 'message', contains('QuotaExceededError')),
        ),
      );
    });
  });

  group('3. 权限绕过与归档炸弹防护 (R53-A1)', () {
    test('Archive.openForMode / createZip / extractZip / extract / extractTo 强制校验 files 权限', () async {
      final rt = _createRuntime(
        'archive_perm_denied',
        permissionOverride: (perm, _) async => perm != GbMiniAppPermission.files,
      );
      await GbMiniAppPermissionManager.instance.setGrant(
        rt.appId,
        GbMiniAppPermission.files,
        GbPermissionGrant.denied,
      );

      final archiveApi = rt.bindings['Archive']! as Map<String, Object?>;
      final openForMode = archiveApi['openForMode']! as ScriptingCallable;
      final createZip = archiveApi['createZip']! as ScriptingCallable;
      final extractZip = archiveApi['extractZip']! as ScriptingCallable;

      await rt.bridge.sandbox.writeAsString('Documents/a.txt', 'secret');
      final zipBytes = ScriptingPackageImporter.buildStoredZip(<String, Uint8List>{
        'a.txt': Uint8List.fromList(utf8.encode('secret')),
      });
      await rt.bridge.sandbox.writeAsBytes('Documents/a.zip', zipBytes);

      // 同步 openForMode 被拒
      expect(
        () => openForMode.callSync(const ['Documents/a.zip', 'read']),
        throwsA(isA<StateError>()),
      );
      // 异步 createZip / extractZip 被拒
      await expectLater(
        () => createZip.callAsync(const [
          <String, Object?>{'source': 'Documents/a.txt', 'destination': 'Documents/out.zip'},
        ]),
        throwsA(isA<StateError>()),
      );
      await expectLater(
        () => extractZip.callAsync(const [
          <String, Object?>{'source': 'Documents/a.zip', 'destination': 'Documents/out'},
        ]),
        throwsA(isA<StateError>()),
      );

      // 先在有权限时打开句柄，随后撤销权限，后续 extract / extractTo / entries 全部被拒
      await GbMiniAppPermissionManager.instance.setGrant(
        rt.appId,
        GbMiniAppPermission.files,
        GbPermissionGrant.granted,
      );
      final handle = openForMode.callSync(const ['Documents/a.zip', 'read'])! as Map<String, Object?>;
      final entriesFn = handle['entries']! as ScriptingCallable;
      final extractFn = handle['extract']! as ScriptingCallable;
      final extractToFn = handle['extractTo']! as ScriptingCallable;

      await GbMiniAppPermissionManager.instance.setGrant(
        rt.appId,
        GbMiniAppPermission.files,
        GbPermissionGrant.denied,
      );
      expect(() => entriesFn.callSync(const []), throwsA(isA<StateError>()));
      await expectLater(() => extractFn.callAsync(const ['a.txt']), throwsA(isA<StateError>()));
      await expectLater(
        () => extractToFn.callAsync(const ['a.txt', 'Documents/ex.txt']),
        throwsA(isA<StateError>()),
      );
    });

    test('Archive.openForMode.extract / extractTo 校验条目路径防穿越', () async {
      final rt = _createRuntime('archive_open_traversal');
      final archiveApi = rt.bindings['Archive']! as Map<String, Object?>;
      final openForMode = archiveApi['openForMode']! as ScriptingCallable;

      final zipBytes = ScriptingPackageImporter.buildStoredZip(<String, Uint8List>{
        'ok.txt': Uint8List.fromList(utf8.encode('ok')),
      });
      await rt.bridge.sandbox.writeAsBytes('Documents/test.zip', zipBytes);

      final handle = openForMode.callSync(const ['Documents/test.zip', 'read'])! as Map<String, Object?>;
      final extractFn = handle['extract']! as ScriptingCallable;
      final extractToFn = handle['extractTo']! as ScriptingCallable;

      for (final badEntry in const <String>[
        '../escape.txt',
        'sub/../../escape.txt',
        '/etc/passwd',
        'bad\u0000name.txt',
      ]) {
        await expectLater(
          () => extractFn.callAsync([badEntry]),
          throwsA(isA<ArgumentError>()),
          reason: 'openForMode.extract must reject "$badEntry"',
        );
        await expectLater(
          () => extractToFn.callAsync([badEntry, 'Documents/out.txt']),
          throwsA(isA<ArgumentError>()),
          reason: 'openForMode.extractTo must reject "$badEntry"',
        );
      }
    });

    test('Archive.createZip 限制目录递归深度 (>32) 与最大条目数 (>2000)', () async {
      final rt = _createRuntime('archive_create_limits');
      final archiveApi = rt.bindings['Archive']! as Map<String, Object?>;
      final createZip = archiveApi['createZip']! as ScriptingCallable;

      // 构造 34 层嵌套目录，超过 maxDepth=32
      final deepRel = List<String>.generate(34, (i) => 'd$i').join('/');
      await rt.bridge.sandbox.writeAsString('Documents/deep/$deepRel/leaf.txt', 'x');
      await expectLater(
        () => createZip.callAsync(const [
          <String, Object?>{'source': 'Documents/deep', 'destination': 'Documents/deep.zip'},
        ]),
        throwsA(isA<StateError>()),
      );

      // 构造 2001 个文件，超过 maxEntries=2000
      final manyDir = Directory('${rt.bridge.sandbox.documentsPath}/many_src')..createSync(recursive: true);
      for (var i = 0; i < 2001; i++) {
        File('${manyDir.path}/f_$i.txt').writeAsBytesSync(const <int>[0x61]);
      }
      await expectLater(
        () => createZip.callAsync(const [
          <String, Object?>{'source': 'Documents/many_src', 'destination': 'Documents/many_src.zip'},
        ]),
        throwsA(isA<StateError>()),
      );
    });

    test('Zip.archive / Zip.extract / Archive.extractZip 强制条目数、单条目与总字节上限', () async {
      final rt = _createRuntime('zip_archive_caps');
      final zipApi = rt.bindings['Zip']! as Map<String, Object?>;
      final archiveApi = rt.bindings['Archive']! as Map<String, Object?>;
      final zipArchive = zipApi['archive']! as ScriptingCallable;
      final zipExtract = zipApi['extract']! as ScriptingCallable;
      final archiveExtractZip = archiveApi['extractZip']! as ScriptingCallable;

      // 1) Zip.archive 条目数 > 2000 抛错
      final tooManyMap = <String, Object?>{
        for (var i = 0; i < 2001; i++) 'f_$i.txt': 'x',
      };
      expect(() => zipArchive.callSync([tooManyMap]), throwsA(isA<StateError>()));

      // 2) Zip.archive 单条目 > 16 MiB 抛错
      final singleOver = Uint8List(16 * 1024 * 1024 + 1);
      expect(
        () => zipArchive.callSync([<String, Object?>{'big.bin': singleOver}]),
        throwsA(anyOf(isA<RangeError>(), isA<StateError>())),
      );

      // 3) Zip.archive 总字节 > 32 MiB 抛错 (3 * 12 MiB = 36 MiB)
      final chunk12M = Uint8List(12 * 1024 * 1024);
      expect(
        () => zipArchive.callSync([
          <String, Object?>{'a.bin': chunk12M, 'b.bin': chunk12M, 'c.bin': chunk12M},
        ]),
        throwsA(isA<StateError>()),
      );

      // 4) Zip.extract 与 Archive.extractZip 拒绝条目数 > 2000 的 ZIP
      final manyEntriesZip = _buildStoredZipManyEntries(2001);
      expect(
        () => zipExtract.callSync([ScriptingEngine.createJsUint8Array(manyEntriesZip)]),
        throwsA(isA<StateError>()),
      );

      await rt.bridge.sandbox.writeAsBytes('Documents/many.zip', manyEntriesZip);
      await expectLater(
        () => archiveExtractZip.callAsync(const [
          <String, Object?>{'source': 'Documents/many.zip', 'destination': 'Documents/many_out'},
        ]),
        throwsA(isA<StateError>()),
      );
    });

    test('UIImage.fromFile 与 PDFDocument 访问沙盒文件前必须校验 files 权限', () async {
      final rt = _createRuntime(
        'uiimage_pdf_perm',
        permissionOverride: (perm, _) async => perm != GbMiniAppPermission.files,
      );
      await GbMiniAppPermissionManager.instance.setGrant(
        rt.appId,
        GbMiniAppPermission.files,
        GbPermissionGrant.denied,
      );

      await rt.bridge.sandbox.writeAsBytes('Documents/pic.png', Uint8List.fromList(const [1, 2, 3, 4]));
      await rt.bridge.sandbox.writeAsString('Documents/doc.pdf', '%PDF-1.4\n%%EOF');

      final uiImage = rt.bindings['UIImage']! as Map<String, Object?>;
      final fromFile = uiImage['fromFile']! as ScriptingCallable;
      expect(
        () => fromFile.callSync(const ['Documents/pic.png']),
        throwsA(isA<StateError>()),
      );

      final pdfApi = rt.bindings['PDFDocument']! as Map<String, Object?>;
      final pdfCtor = pdfApi['__ctor__']! as ScriptingCallable;
      final pdfHandle = pdfCtor.callSync(const ['Documents/doc.pdf'])! as Map<String, Object?>;
      final pdfOpen = pdfHandle['open']! as ScriptingCallable;
      await expectLater(() => pdfOpen.callAsync(const []), throwsA(isA<StateError>()));

      // 允许权限后 UIImage.fromFile 可正常读取
      await GbMiniAppPermissionManager.instance.setGrant(
        rt.appId,
        GbMiniAppPermission.files,
        GbPermissionGrant.granted,
      );
      final img = fromFile.callSync(const ['Documents/pic.png'])! as Map<String, Object?>;
      expect(img['__gb_uiimage__'], isTrue);
    });

    test('CloudSharedData.writeFile / readFile 校验 storage 权限并限制单值 4 MiB 与总容量 16 MiB', () async {
      // 权限被拒绝时 writeFile / readFile 均抛 StateError
      final deniedRt = _createRuntime(
        'cloud_denied',
        permissionOverride: (perm, _) async => perm != GbMiniAppPermission.storage,
      );
      final deniedCtor = (deniedRt.bindings['CloudSharedData']! as Map<String, Object?>)['__ctor__']!
          as ScriptingCallable;
      final deniedStore = deniedCtor.callSync(const ['s_denied'])! as Map<String, Object?>;
      await expectLater(
        () => (deniedStore['writeFile']! as ScriptingCallable).callAsync(const ['hello']),
        throwsA(isA<StateError>()),
      );
      await expectLater(
        () => (deniedStore['readFile']! as ScriptingCallable).callAsync(const []),
        throwsA(isA<StateError>()),
      );

      // 权限允许时：正常读写 + 单值 4 MiB 上限 + 总容量 16 MiB 上限
      final rt = _createRuntime('cloud_quota');
      final ctor = (rt.bindings['CloudSharedData']! as Map<String, Object?>)['__ctor__']!
          as ScriptingCallable;
      final s0 = ctor.callSync(const ['store_0'])! as Map<String, Object?>;
      final write0 = s0['writeFile']! as ScriptingCallable;
      final read0 = s0['readFile']! as ScriptingCallable;

      expect(await write0.callAsync(const ['hello cloud']), isTrue);
      final readBack = await read0.callAsync(const []) as Map<String, Object?>;
      expect((readBack['toUTF8String']! as ScriptingCallable).callSync(const []), 'hello cloud');

      // 单次写入 > 4 MiB 抛 RangeError
      final over4M = Uint8List(4 * 1024 * 1024 + 1);
      await expectLater(() => write0.callAsync([over4M]), throwsA(isA<RangeError>()));

      // 清空先前测试键后验证累计写入 4 个 4 MiB = 16 MiB 放行，第 5 个超出 16 MiB 抛 StateError
      MiniAppHostBridge.clearSharedKvForTest();
      final exact4M = Uint8List(4 * 1024 * 1024);
      for (var i = 0; i < 4; i++) {
        final store = ctor.callSync(['quota_$i'])! as Map<String, Object?>;
        expect(await (store['writeFile']! as ScriptingCallable).callAsync([exact4M]), isTrue);
      }
      final store5 = ctor.callSync(const ['quota_4'])! as Map<String, Object?>;
      await expectLater(
        () => (store5['writeFile']! as ScriptingCallable).callAsync([Uint8List(16)]),
        throwsA(isA<StateError>()),
      );
    });
  });

  group('4. 全量 Base64 解码上限与 _coerceBytes 自引用/体积守卫 (R53-A1)', () {
    test('超大 Base64 在预检阶段抛 RangeError，避免 OOM 分配', () async {
      final rt = _createRuntime('base64_oom_guard');
      final crypto = rt.bindings['Crypto']! as Map<String, Object?>;
      final dataApi = rt.bindings['Data']! as Map<String, Object?>;
      final uiImage = rt.bindings['UIImage']! as Map<String, Object?>;
      final jwtApi = rt.bindings['JWT']! as Map<String, Object?>;
      final pasteboard = rt.bindings['Pasteboard']! as Map<String, Object?>;
      final pdfApi = rt.bindings['PDFDocument']! as Map<String, Object?>;

      // > 16 MiB 解码体积的 Base64 字符串 (22,369,628 chars -> ~16 MiB + 3 bytes)
      final over16MB64 = 'A' * (((16 * 1024 * 1024 + 3) ~/ 3) * 4);

      expect(
        () => (crypto['base64Decode']! as ScriptingCallable).callSync([over16MB64]),
        throwsA(isA<RangeError>()),
      );
      expect(
        () => (dataApi['fromBase64String']! as ScriptingCallable).callSync([over16MB64]),
        throwsA(isA<RangeError>()),
      );
      expect(
        () => (uiImage['fromBase64String']! as ScriptingCallable).callSync([over16MB64]),
        throwsA(isA<RangeError>()),
      );
      expect(
        () => (crypto['aesCbcDecrypt']! as ScriptingCallable).callSync([
          over16MB64,
          '0123456789abcdef',
          '0123456789abcdef',
        ]),
        throwsA(isA<RangeError>()),
      );
      expect(
        () => (crypto['aesGcmDecrypt']! as ScriptingCallable).callSync([
          over16MB64,
          '0123456789abcdef',
          '0123456789ab',
        ]),
        throwsA(isA<RangeError>()),
      );
      await expectLater(
        () => (pasteboard['setImage']! as ScriptingCallable).callAsync([over16MB64]),
        throwsA(isA<RangeError>()),
      );

      // JWT 段上限 (1 MiB)
      final over1MB64 = 'A' * (((1024 * 1024 + 3) ~/ 3) * 4);
      expect(
        () => (jwtApi['decode']! as ScriptingCallable).callSync(['$over1MB64.e30.sig']),
        throwsA(isA<RangeError>()),
      );

      // PDFDocument data: URL 超过 32 MiB 抛 RangeError
      final over32MB64 = 'A' * (((32 * 1024 * 1024 + 3) ~/ 3) * 4);
      final pdfHandle = (pdfApi['__ctor__']! as ScriptingCallable)
          .callSync(['data:application/pdf;base64,$over32MB64'])! as Map<String, Object?>;
      await expectLater(
        () => (pdfHandle['open']! as ScriptingCallable).callAsync(const []),
        throwsA(isA<RangeError>()),
      );

      // 合法 Base64 仍正常解码
      final ok = (crypto['base64Decode']! as ScriptingCallable).callSync([base64Encode(utf8.encode('GrassBag'))]);
      expect(ok, 'GrassBag');
    });

    test('_coerceBytes 拦截自引用、互引用、超深嵌套与超长载荷，避免 StackOverflowError/OOM', () {
      final rt = _createRuntime('coerce_bytes_guard');
      final dataApi = rt.bindings['Data']! as Map<String, Object?>;
      final fromBytes = dataApi['fromBytes']! as ScriptingCallable;

      // 1) 直接自引用: toBytes() 返回自身
      final selfObj = <String, Object?>{};
      selfObj['toBytes'] = ScriptingHostFunction.sync((_) => selfObj);
      expect(() => fromBytes.callSync([selfObj]), throwsA(isA<StateError>()));

      // 2) 间接环引用: a.toBytes() -> b, b.toBytes() -> a
      final objA = <String, Object?>{};
      final objB = <String, Object?>{};
      objA['toBytes'] = ScriptingHostFunction.sync((_) => objB);
      objB['toBytes'] = ScriptingHostFunction.sync((_) => objA);
      expect(() => fromBytes.callSync([objA]), throwsA(isA<StateError>()));

      // 3) 4 层以内合法嵌套允许，5 层超深拒绝
      Map<String, Object?> wrapDepth(int depth, Object leaf) {
        Object cur = leaf;
        for (var i = 0; i < depth; i++) {
          final inner = cur;
          cur = <String, Object?>{
            'toBytes': ScriptingHostFunction.sync((_) => inner),
          };
        }
        return cur as Map<String, Object?>;
      }

      final okDepth4 = fromBytes.callSync([wrapDepth(4, const [65, 66])])! as Map<String, Object?>;
      expect((okDepth4['toUTF8String']! as ScriptingCallable).callSync(const []), 'AB');
      expect(() => fromBytes.callSync([wrapDepth(5, const [65, 66])]), throwsA(isA<StateError>()));

      // 4) 超出 32 MiB 上限抛 RangeError
      final over32M = Uint8List(32 * 1024 * 1024 + 1);
      expect(() => fromBytes.callSync([over32M]), throwsA(isA<RangeError>()));
    });
  });

  group('5. _MiniAppSqlEngine 泄漏、保留键、并发事务与 DoS 上限防护 (R53-A1)', () {
    test('dispose() 清理 _sqlEngines；Database.open 限制最大 16 个同时打开库；close() 释放槽位', () {
      final rt = _createRuntime('sql_lifecycle_cap');
      final db = rt.bindings['Database']! as Map<String, Object?>;
      final openFn = db['open']! as ScriptingCallable;

      final handles = <Map<String, Object?>>[];
      for (var i = 0; i < MiniAppHostBridge.maxOpenSqlDatabases; i++) {
        handles.add(openFn.callSync(['db_$i'])! as Map<String, Object?>);
      }
      expect(rt.bridge.openSqlEngineCount, MiniAppHostBridge.maxOpenSqlDatabases);

      // 第 17 个库超限抛 StateError
      expect(() => openFn.callSync(const ['db_overflow']), throwsA(isA<StateError>()));

      // 重复打开已存在的库不占新槽位
      expect(openFn.callSync(const ['db_0']), isNotNull);

      // close() 释放槽位后可打开新库
      expect((handles.first['close']! as ScriptingCallable).callSync(const []), isTrue);
      expect(rt.bridge.openSqlEngineCount, MiniAppHostBridge.maxOpenSqlDatabases - 1);
      expect(openFn.callSync(const ['db_after_close']), isNotNull);
      expect(rt.bridge.openSqlEngineCount, MiniAppHostBridge.maxOpenSqlDatabases);

      // dispose() 显式清空 _sqlEngines
      rt.bridge.dispose();
      expect(rt.bridge.openSqlEngineCount, 0);
    });

    test('Database.drop 与 KV 表写入拦截 __sql_* 保留前缀键，防止破坏 SQL 内部存储', () async {
      final rt = _createRuntime(
        'sql_reserved_prefix',
        persistKv: true,
        stillInstalled: () => true,
      );
      final db = rt.bindings['Database']! as Map<String, Object?>;
      final exec = db['exec']! as ScriptingCallable;
      final query = db['query']! as ScriptingCallable;
      final drop = db['drop']! as ScriptingCallable;
      final insert = db['insert']! as ScriptingCallable;

      exec.callSync(const ['CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT)']);
      exec.callSync(const ['INSERT INTO notes (id, body) VALUES (?, ?)', [1, 'safe']]);
      await rt.bridge.flushStorageNow();

      // 尝试 drop 或 insert 到 __sql_* 保留键必须被拦截
      expect(drop.callSync(const ['__sql_default']), isFalse);
      expect(drop.callSync(const ['__SQL_default']), isFalse);
      expect(insert.callSync(const ['__sql_default', {'hack': true}]), isNull);

      // 持久化数据完好无损
      await rt.bridge.flushStorageNow();
      final persisted = await GrassBagStorage.instance.loadMiniAppKv(rt.appId);
      final gbDb = persisted['__gb_db__']! as Map;
      expect(gbDb['__sql_default'], isA<Map>());

      final rows = query.callSync(const ['SELECT body FROM notes'])! as List<Object?>;
      expect(rows, hasLength(1));
      expect((rows.first! as Map)['body'], 'safe');
    });

    test('异步 transaction 串行互斥执行：并发失败回滚不会抹除其他已提交事务数据，且拒绝嵌套 transaction', () async {
      final rt = _createRuntime('sql_concurrent_tx');
      final db = rt.bindings['Database']! as Map<String, Object?>;
      final exec = db['exec']! as ScriptingCallable;
      final query = db['query']! as ScriptingCallable;
      final txFn = db['transaction']! as ScriptingCallable;

      exec.callSync(const ['CREATE TABLE ledger (id INTEGER PRIMARY KEY, label TEXT)']);

      final tx1Started = Completer<void>();
      final tx1Proceed = Completer<void>();
      final events = <String>[];

      final f1 = txFn.callAsync([
        ScriptingHostFunction.async((args) async {
          events.add('tx1_start');
          final conn = args.first! as Map<String, Object?>;
          (conn['exec']! as ScriptingCallable).callSync(const [
            'INSERT INTO ledger (id, label) VALUES (?, ?)',
            [1, 'committed_by_tx1'],
          ]);
          tx1Started.complete();
          await tx1Proceed.future;
          events.add('tx1_commit');
          return 'tx1_ok';
        }),
      ]);

      await tx1Started.future;

      // 在 tx1 尚未提交时并发发起 tx2（且 tx2 内部写入后抛错回滚）
      final f2 = txFn.callAsync([
        ScriptingHostFunction.async((args) async {
          events.add('tx2_start');
          final conn = args.first! as Map<String, Object?>;
          (conn['exec']! as ScriptingCallable).callSync(const [
            'INSERT INTO ledger (id, label) VALUES (?, ?)',
            [2, 'rolled_back_by_tx2'],
          ]);
          throw StateError('tx2 boom');
        }),
      ]);

      // 给微任务队列一次机会，确认 tx2 必须等待 tx1 完成
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(events, equals(const ['tx1_start']));

      tx1Proceed.complete();
      expect(await f1, 'tx1_ok');
      await expectLater(f2, throwsA(isA<StateError>()));

      // 执行顺序严格串行
      expect(events, equals(const ['tx1_start', 'tx1_commit', 'tx2_start']));

      // tx1 的提交必须保留，tx2 的写入已干净回滚
      final rows = query.callSync(const ['SELECT id, label FROM ledger ORDER BY id'])! as List<Object?>;
      expect(rows, hasLength(1));
      expect((rows.first! as Map)['label'], 'committed_by_tx1');

      // 嵌套 transaction 立即抛 StateError 而非死锁
      await expectLater(
        () => txFn.callAsync([
          ScriptingHostFunction.async((args) async {
            final conn = args.first! as Map<String, Object?>;
            await (conn['transaction']! as ScriptingCallable).callAsync([
              ScriptingHostFunction.async((_) async => 'nested'),
            ]);
            return null;
          }),
        ]),
        throwsA(isA<StateError>()),
      );
    });

    test('手动 BEGIN 拒绝嵌套且单语句/批处理异常自动清理快照，不锁死后续持久化', () async {
      final rt = _createRuntime(
        'sql_manual_tx_recovery',
        persistKv: true,
        stillInstalled: () => true,
      );
      final db = rt.bindings['Database']! as Map<String, Object?>;
      final exec = db['exec']! as ScriptingCallable;
      final query = db['query']! as ScriptingCallable;

      exec.callSync(const ['CREATE TABLE kv (id INTEGER PRIMARY KEY, val TEXT)']);

      // 1) 嵌套 BEGIN 抛 StateError，外层事务仍可正常 COMMIT
      exec.callSync(const ['BEGIN']);
      exec.callSync(const ['INSERT INTO kv (id, val) VALUES (?, ?)', [1, 'v1']]);
      expect(() => exec.callSync(const ['BEGIN']), throwsA(isA<StateError>()));
      exec.callSync(const ['COMMIT']);
      expect((query.callSync(const ['SELECT id FROM kv'])! as List).length, 1);

      // 2) 手动 BEGIN 后单语句失败 -> 自动回滚并清理 _manualTxSnapshot，不锁死持久化
      exec.callSync(const ['BEGIN']);
      exec.callSync(const ['INSERT INTO kv (id, val) VALUES (?, ?)', [2, 'uncommitted']]);
      expect(
        () => exec.callSync(const ['INSERT INTO missing_table (id) VALUES (99)']),
        throwsA(isA<StateError>()),
      );
      // 确认 v2 已回滚
      expect((query.callSync(const ['SELECT id FROM kv'])! as List).length, 1);

      // 后续正常写入必须能够正常触发持久化（说明 _manualTxSnapshot 没有残留）
      exec.callSync(const ['INSERT INTO kv (id, val) VALUES (?, ?)', [3, 'persisted_after_err']]);
      await rt.bridge.flushStorageNow();
      final persisted = await GrassBagStorage.instance.loadMiniAppKv(rt.appId);
      final gbDb = persisted['__gb_db__']! as Map;
      final sqlSnap = gbDb['__sql_default']! as Map;
      final kvRows = ((sqlSnap['tables']! as Map)['kv']! as Map)['rows']! as List;
      expect(kvRows.map((e) => (e as Map)['val']).toList(), contains('persisted_after_err'));

      // 3) 批处理中 BEGIN 后失败同样回滚并清理快照
      expect(
        () => exec.callSync(const [
          'BEGIN; INSERT INTO kv (id, val) VALUES (4, \'tmp\'); INVALID SYNTAX; COMMIT;',
        ]),
        throwsA(isA<FormatException>()),
      );
      final afterBatchRows = query.callSync(const ['SELECT id FROM kv'])! as List<Object?>;
      expect(afterBatchRows.map((r) => (r! as Map)['id']).toList(), equals(const [1, 3]));
    });

    test('_MiniAppSqlEngine 强制 SQL 长度、批处理语句数、表数、单 INSERT tuple 数与单表行数硬上限', () {
      final rt = _createRuntime('sql_dos_limits');
      final db = rt.bindings['Database']! as Map<String, Object?>;
      final exec = db['exec']! as ScriptingCallable;
      final query = db['query']! as ScriptingCallable;

      // 1) 单次 SQL 最大长度 256 KiB
      final hugeSql = 'SELECT ${'1' * (256 * 1024 + 1)} FROM t';
      expect(() => exec.callSync([hugeSql]), throwsA(isA<RangeError>()));
      expect(() => query.callSync([hugeSql]), throwsA(isA<RangeError>()));

      // 2) 单次批处理最大语句数 200
      final batch201 = List<String>.filled(201, 'SELECT 1 FROM missing').join(';');
      expect(() => exec.callSync([batch201]), throwsA(isA<RangeError>()));

      // 3) 单次 INSERT 最大 tuple 数 2000
      exec.callSync(const ['CREATE TABLE big (v INTEGER)']);
      final tuples2001 = List<String>.filled(2001, '(1)').join(',');
      expect(
        () => exec.callSync(['INSERT INTO big (v) VALUES $tuples2001']),
        throwsA(isA<RangeError>()),
      );

      // 4) 单表最大行数 50,000（在手动事务中分 25 批各插 2000 行，第 50,001 行拒绝）
      final tuples2000 = List<String>.filled(2000, '(1)').join(',');
      final insert2000 = 'INSERT INTO big (v) VALUES $tuples2000';
      exec.callSync(const ['BEGIN']);
      for (var i = 0; i < 25; i++) {
        exec.callSync([insert2000]);
      }
      exec.callSync(const ['COMMIT']);
      final countRes = query.callSync(const ['SELECT COUNT(*) AS cnt FROM big'])! as List<Object?>;
      expect((countRes.first! as Map)['cnt'], 50000);
      expect(
        () => exec.callSync(const ['INSERT INTO big (v) VALUES (1)']),
        throwsA(isA<StateError>()),
      );

      // 5) 单库最大表数 64（已建 1 张 big，再建 63 张成功，第 65 张拒绝）
      for (var i = 0; i < 63; i++) {
        exec.callSync(['CREATE TABLE t_$i (id INTEGER)']);
      }
      expect(
        () => exec.callSync(const ['CREATE TABLE t_overflow (id INTEGER)']),
        throwsA(isA<StateError>()),
      );
    });
  });
}
