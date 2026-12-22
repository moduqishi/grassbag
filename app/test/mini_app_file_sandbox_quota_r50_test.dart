import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/ui_adapter/mini_app_io_io.dart';

void main() {
  String uniqueAppId(String prefix) =>
      '${prefix}_${DateTime.now().microsecondsSinceEpoch}_$pid';

  group('MiniAppFileSandbox quota configuration & defaults (R50-A3)', () {
    test('exposes 16 MiB single-file and 64 MiB total defaults and validates bounds', () {
      expect(MiniAppFileSandbox.defaultMaxSingleFileBytes, 16 * 1024 * 1024);
      expect(MiniAppFileSandbox.defaultMaxSandboxTotalBytes, 64 * 1024 * 1024);

      final defaultSandbox = MiniAppFileSandbox(uniqueAppId('r50_defaults'));
      expect(defaultSandbox.maxSingleFileBytes, 16 * 1024 * 1024);
      expect(defaultSandbox.maxSandboxTotalBytes, 64 * 1024 * 1024);

      expect(
        () => MiniAppFileSandbox(uniqueAppId('r50_bad_single'), maxSingleFileBytes: 0),
        throwsA(isA<ArgumentError>()),
      );
      expect(
        () => MiniAppFileSandbox(uniqueAppId('r50_bad_single_neg'), maxSingleFileBytes: -1),
        throwsA(isA<ArgumentError>()),
      );
      expect(
        () => MiniAppFileSandbox(uniqueAppId('r50_bad_total'), maxSandboxTotalBytes: 0),
        throwsA(isA<ArgumentError>()),
      );
      expect(
        () => MiniAppFileSandbox(uniqueAppId('r50_bad_total_neg'), maxSandboxTotalBytes: -10),
        throwsA(isA<ArgumentError>()),
      );
    });
  });

  group('MiniAppFileSandbox write / append / copy / syncPackageFiles quotas (R50-A3)', () {
    late MiniAppFileSandbox sandbox;

    setUp(() {
      sandbox = MiniAppFileSandbox(
        uniqueAppId('r50_quota'),
        maxSingleFileBytes: 64,
        maxSandboxTotalBytes: 128,
      );
    });

    tearDown(() async {
      await sandbox.purgeSandbox();
    });

    test('writeAsBytes and writeAsBytesSync enforce single-file and total quotas with overwrite delta', () async {
      // Single-file limit boundary: 64 allowed, 65 rejected (async & sync)
      await sandbox.writeAsBytes('Documents/a.bin', Uint8List(64));
      expect((await sandbox.readAsBytes('Documents/a.bin')).length, 64);

      await expectLater(
        () => sandbox.writeAsBytes('Documents/too_big.bin', Uint8List(65)),
        throwsA(isA<FileSystemException>()),
      );
      expect(await sandbox.exists('Documents/too_big.bin'), isFalse);

      expect(
        () => sandbox.writeAsBytesSync('Documents/too_big_sync.bin', Uint8List(65)),
        throwsA(isA<FileSystemException>()),
      );
      expect(sandbox.existsSync('Documents/too_big_sync.bin'), isFalse);

      // Fill remaining 64 bytes -> total 128 == quota
      sandbox.writeAsBytesSync('Documents/b.bin', Uint8List(64));
      expect(sandbox.readAsBytesSync('Documents/b.bin').length, 64);

      // Adding even 1 extra byte in a new file exceeds 128 total quota
      await expectLater(
        () => sandbox.writeAsBytes('Documents/c.bin', Uint8List(1)),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        () => sandbox.writeAsBytesSync('Documents/c_sync.bin', Uint8List(1)),
        throwsA(isA<FileSystemException>()),
      );

      // Overwriting existing file deducts existing regular file size (no false rejection)
      await sandbox.writeAsBytes('Documents/a.bin', Uint8List.fromList(List<int>.filled(64, 7)));
      expect(await sandbox.readAsBytes('Documents/a.bin'), Uint8List.fromList(List<int>.filled(64, 7)));

      sandbox.writeAsBytesSync('Documents/b.bin', Uint8List.fromList(List<int>.filled(32, 9)));
      expect(sandbox.readAsBytesSync('Documents/b.bin').length, 32);

      // Now 32 bytes are free; 32 succeeds, 33 fails
      await sandbox.writeAsBytes('Documents/c.bin', Uint8List(32));
      expect(await sandbox.exists('Documents/c.bin'), isTrue);
      await expectLater(
        () => sandbox.writeAsBytes('Documents/d.bin', Uint8List(1)),
        throwsA(isA<FileSystemException>()),
      );
    });

    test('writeAsString and writeAsStringSync enforce UTF-8 byte limits and total quota', () async {
      // 22 Chinese characters = 66 UTF-8 bytes (> 64 single-file limit, even though string.length == 22)
      final multiByteOverflow = '中' * 22;
      await expectLater(
        () => sandbox.writeAsString('Documents/utf8_async.txt', multiByteOverflow),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        () => sandbox.writeAsStringSync('Documents/utf8_sync.txt', multiByteOverflow),
        throwsA(isA<FileSystemException>()),
      );

      // 21 Chinese characters = 63 UTF-8 bytes (<= 64)
      final multiByteOk = '中' * 21;
      await sandbox.writeAsString('Documents/utf8_ok.txt', multiByteOk);
      expect(await sandbox.readAsString('Documents/utf8_ok.txt'), multiByteOk);

      // Overwrite with 64 ASCII bytes stays within quota; adding second 65-byte write rejected
      sandbox.writeAsStringSync('Documents/utf8_ok.txt', 'a' * 64);
      expect(sandbox.readAsStringSync('Documents/utf8_ok.txt'), 'a' * 64);

      sandbox.writeAsStringSync('Documents/second.txt', 'b' * 64);
      await expectLater(
        () => sandbox.writeAsString('Documents/third.txt', 'c'),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        () => sandbox.writeAsStringSync('Documents/third_sync.txt', 'c'),
        throwsA(isA<FileSystemException>()),
      );
    });

    test('appendText and appendTextSync stop exponential read+append amplification and enforce total quota', () async {
      // Sync exponential read+append attack (doubling payload in a loop)
      sandbox.writeAsStringSync('Documents/bomb_sync.txt', 'A' * 8);
      var syncCaught = false;
      for (var i = 0; i < 16; i++) {
        final current = sandbox.readAsStringSync('Documents/bomb_sync.txt');
        try {
          sandbox.appendTextSync('Documents/bomb_sync.txt', current);
        } on FileSystemException {
          syncCaught = true;
          break;
        }
      }
      expect(syncCaught, isTrue);
      expect(sandbox.readAsBytesSync('Documents/bomb_sync.txt').length, 64);

      // Async exponential read+append attack in second file -> hits single-file limit (64)
      await sandbox.writeAsString('Documents/bomb_async.txt', 'B' * 8);
      var asyncCaught = false;
      for (var i = 0; i < 16; i++) {
        final current = await sandbox.readAsString('Documents/bomb_async.txt');
        try {
          await sandbox.appendText('Documents/bomb_async.txt', current);
        } on FileSystemException {
          asyncCaught = true;
          break;
        }
      }
      expect(asyncCaught, isTrue);
      expect((await sandbox.readAsBytes('Documents/bomb_async.txt')).length, 64);

      // Total quota is now 64 + 64 = 128; appending to a third file fails total quota
      await expectLater(
        () => sandbox.appendText('Documents/overflow.txt', 'x'),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        () => sandbox.appendTextSync('Documents/overflow_sync.txt', 'x'),
        throwsA(isA<FileSystemException>()),
      );
      expect(await sandbox.exists('Documents/overflow.txt'), isFalse);
      expect(sandbox.existsSync('Documents/overflow_sync.txt'), isFalse);
    });

    test('copyFile and copyFileSync enforce single-file, total quota, and overwrite delta without temp leaks', () async {
      await sandbox.writeAsBytes('Documents/src.bin', Uint8List.fromList(List<int>.generate(50, (i) => i)));
      await sandbox.copyFile('Documents/src.bin', 'Documents/copy1.bin');
      expect(
        await sandbox.readAsBytes('Documents/copy1.bin'),
        await sandbox.readAsBytes('Documents/src.bin'),
      );

      // Usage is now 100 / 128; copying 50 bytes to a new file needs 150 > 128 -> rejected
      await expectLater(
        () => sandbox.copyFile('Documents/src.bin', 'Documents/copy2.bin'),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        () => sandbox.copyFileSync('Documents/src.bin', 'Documents/copy2_sync.bin'),
        throwsA(isA<FileSystemException>()),
      );
      expect(await sandbox.exists('Documents/copy2.bin'), isFalse);
      expect(sandbox.existsSync('Documents/copy2_sync.bin'), isFalse);

      // Overwriting existing copy1.bin via copyFileSync deducts existing 50 bytes -> 100 <= 128 -> succeeds
      sandbox.copyFileSync('Documents/src.bin', 'Documents/copy1.bin');
      expect(sandbox.readAsBytesSync('Documents/copy1.bin').length, 50);

      // Oversized file planted directly on disk inside sandbox cannot be copied
      File('${sandbox.documentsPath}/planted_big.bin').writeAsBytesSync(Uint8List(80));
      await expectLater(
        () => sandbox.copyFile('Documents/planted_big.bin', 'Documents/copied_big.bin'),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        () => sandbox.copyFileSync('Documents/planted_big.bin', 'Documents/copied_big_sync.bin'),
        throwsA(isA<FileSystemException>()),
      );

      // Ensure no leftover .gb_copy_*.tmp files exist in Documents
      final names = await sandbox.listContents('Documents');
      expect(names.where((n) => n.startsWith('.gb_copy_')), isEmpty);
    });

    test('copyFile and copyFileSync stream multi-chunk files larger than 64 KiB cleanly', () async {
      final largeSandbox = MiniAppFileSandbox(
        uniqueAppId('r50_multichunk'),
        maxSingleFileBytes: 200 * 1024,
        maxSandboxTotalBytes: 420 * 1024,
      );
      addTearDown(() async => largeSandbox.purgeSandbox());

      final payload = Uint8List.fromList(
        List<int>.generate(150 * 1024, (i) => (i * 31 + 7) & 0xff),
      );
      await largeSandbox.writeAsBytes('Documents/large.bin', payload);

      await largeSandbox.copyFile('Documents/large.bin', 'Documents/large_async_copy.bin');
      expect(await largeSandbox.readAsBytes('Documents/large_async_copy.bin'), equals(payload));

      // Usage is now 300 KiB / 420 KiB; copying another 150 KiB (450 KiB > 420 KiB) fails
      expect(
        () => largeSandbox.copyFileSync('Documents/large.bin', 'Documents/large_overflow.bin'),
        throwsA(isA<FileSystemException>()),
      );
      expect(largeSandbox.existsSync('Documents/large_overflow.bin'), isFalse);

      // Overwriting large_async_copy.bin via sync chunked copy succeeds (300 KiB <= 420 KiB)
      largeSandbox.copyFileSync('Documents/large.bin', 'Documents/large_async_copy.bin');
      expect(largeSandbox.readAsBytesSync('Documents/large_async_copy.bin'), equals(payload));
    });

    test('syncPackageFiles enforces single-file and net total quota without false rejection on re-sync', () async {
      // Initial sync totaling 120 bytes (<= 128)
      await sandbox.syncPackageFiles(<String, String>{
        'a.txt': 'a' * 60,
        'b.txt': 'b' * 60,
      });
      expect(await sandbox.readAsString('a.txt'), 'a' * 60);
      expect(await sandbox.readAsString('b.txt'), 'b' * 60);

      // Re-sync where b.txt grows (60 -> 64) and a.txt shrinks (60 -> 56), net = 120 <= 128.
      // Put growing file first in map to prove net-delta accounting does not falsely reject!
      await sandbox.syncPackageFiles(<String, String>{
        'b.txt': 'B' * 64,
        'a.txt': 'A' * 56,
      });
      expect(await sandbox.readAsString('b.txt'), 'B' * 64);
      expect(await sandbox.readAsString('a.txt'), 'A' * 56);

      // Batch exceeding single-file limit via base64 data-URL must throw FileSystemException (not fall back to text)
      final oversizedB64 = base64Encode(Uint8List(65));
      await expectLater(
        () => sandbox.syncPackageFiles(<String, String>{
          'assets/huge.bin': 'data:application/octet-stream;base64,$oversizedB64',
        }),
        throwsA(isA<FileSystemException>()),
      );
      expect(await sandbox.exists('assets/huge.bin'), isFalse);

      // Batch exceeding total quota (64 + 64 + 1 = 129 > 128) is rejected atomically without altering existing files
      await expectLater(
        () => sandbox.syncPackageFiles(<String, String>{
          'a.txt': 'Z' * 64,
          'c.txt': 'X' * 10,
        }),
        throwsA(isA<FileSystemException>()),
      );
      expect(await sandbox.readAsString('a.txt'), 'A' * 56);
      expect(await sandbox.exists('c.txt'), isFalse);
    });

    test('sandbox total quota accounting ignores symlinks pointing to large external files/directories', () async {
      final outsideDir = await Directory.systemTemp.createTemp('gb_r50_ext_quota_');
      addTearDown(() async {
        if (await outsideDir.exists()) await outsideDir.delete(recursive: true);
      });
      final hugeOutsideFile = File('${outsideDir.path}/huge.bin')
        ..writeAsBytesSync(Uint8List(4096));

      await sandbox.createDirectory('Documents');
      try {
        Link('${sandbox.documentsPath}/ext_file_link').createSync(hugeOutsideFile.path);
        Link('${sandbox.documentsPath}/ext_dir_link').createSync(outsideDir.path);
      } on FileSystemException {
        return;
      }

      // External 4 KiB file linked inside sandbox must NOT count toward 128-byte sandbox quota
      await sandbox.writeAsBytes('Documents/regular.bin', Uint8List(64));
      expect((await sandbox.readAsBytes('Documents/regular.bin')).length, 64);
    });
  });

  group('MiniAppFileSandbox bounded non-symlink reads & symlink target guards (R50-A3)', () {
    late MiniAppFileSandbox sandbox;

    setUp(() {
      sandbox = MiniAppFileSandbox(
        uniqueAppId('r50_read'),
        maxSingleFileBytes: 64,
        maxSandboxTotalBytes: 256,
      );
    });

    tearDown(() async {
      await sandbox.purgeSandbox();
    });

    test('readAsBytes / readAsString (async & sync) reject files exceeding maxSingleFileBytes', () async {
      await sandbox.createDirectory('Documents');
      // Plant a regular file larger than maxSingleFileBytes directly on disk
      final oversized = File('${sandbox.documentsPath}/oversized.txt')
        ..writeAsStringSync('X' * 65);
      expect(oversized.lengthSync(), 65);

      await expectLater(
        () => sandbox.readAsBytes('Documents/oversized.txt'),
        throwsA(isA<FileSystemException>()),
      );
      await expectLater(
        () => sandbox.readAsString('Documents/oversized.txt'),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        () => sandbox.readAsBytesSync('Documents/oversized.txt'),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        () => sandbox.readAsStringSync('Documents/oversized.txt'),
        throwsA(isA<FileSystemException>()),
      );

      // Exact boundary (64 bytes) reads cleanly
      final boundary = File('${sandbox.documentsPath}/exact.txt')
        ..writeAsStringSync('Y' * 64);
      expect(boundary.lengthSync(), 64);
      expect(await sandbox.readAsString('Documents/exact.txt'), 'Y' * 64);
      expect(sandbox.readAsStringSync('Documents/exact.txt'), 'Y' * 64);
      expect((await sandbox.readAsBytes('Documents/exact.txt')).length, 64);
      expect(sandbox.readAsBytesSync('Documents/exact.txt').length, 64);
    });

    test('read / write / append / copy reject symlink files even when target is inside sandbox', () async {
      await sandbox.writeAsString('Documents/real.txt', 'hello');
      final linkPath = '${sandbox.documentsPath}/alias.txt';
      try {
        Link(linkPath).createSync('${sandbox.documentsPath}/real.txt');
      } on FileSystemException {
        return;
      }

      await expectLater(
        () => sandbox.readAsBytes('Documents/alias.txt'),
        throwsA(isA<FileSystemException>()),
      );
      await expectLater(
        () => sandbox.readAsString('Documents/alias.txt'),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        () => sandbox.readAsBytesSync('Documents/alias.txt'),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        () => sandbox.readAsStringSync('Documents/alias.txt'),
        throwsA(isA<FileSystemException>()),
      );

      await expectLater(
        () => sandbox.writeAsString('Documents/alias.txt', 'overwrite'),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        () => sandbox.writeAsBytesSync('Documents/alias.txt', Uint8List.fromList(<int>[1, 2])),
        throwsA(isA<FileSystemException>()),
      );
      await expectLater(
        () => sandbox.appendText('Documents/alias.txt', 'more'),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        () => sandbox.appendTextSync('Documents/alias.txt', 'more'),
        throwsA(isA<FileSystemException>()),
      );
      await expectLater(
        () => sandbox.copyFile('Documents/alias.txt', 'Documents/out.txt'),
        throwsA(isA<FileSystemException>()),
      );
      await expectLater(
        () => sandbox.copyFile('Documents/real.txt', 'Documents/alias.txt'),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        () => sandbox.copyFileSync('Documents/alias.txt', 'Documents/out.txt'),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        () => sandbox.copyFileSync('Documents/real.txt', 'Documents/alias.txt'),
        throwsA(isA<FileSystemException>()),
      );

      // Original file remains untouched
      expect(await sandbox.readAsString('Documents/real.txt'), 'hello');
    });
  });

  group('MiniAppFileSandbox non-following symlink deletion (R50-A3)', () {
    late MiniAppFileSandbox sandbox;
    late Directory outsideDir;

    setUp(() async {
      sandbox = MiniAppFileSandbox(uniqueAppId('r50_remove_symlink'));
      outsideDir = await Directory.systemTemp.createTemp('gb_r50_outside_target_');
      await sandbox.createDirectory('Documents');
    });

    tearDown(() async {
      await sandbox.purgeSandbox();
      if (await outsideDir.exists()) {
        await outsideDir.delete(recursive: true);
      }
    });

    test('remove and removeSync unlink external file/dir symlinks without touching external targets', () async {
      final outsideFileA = File('${outsideDir.path}/keep_a.txt')..writeAsStringSync('KEEP_A');
      final outsideFileB = File('${outsideDir.path}/keep_b.txt')..writeAsStringSync('KEEP_B');
      final outsideSubDirA = Directory('${outsideDir.path}/sub_a')..createSync();
      final outsideSubFileA = File('${outsideSubDirA.path}/nested_a.txt')
        ..writeAsStringSync('NESTED_A');
      final outsideSubDirB = Directory('${outsideDir.path}/sub_b')..createSync();
      final outsideSubFileB = File('${outsideSubDirB.path}/nested_b.txt')
        ..writeAsStringSync('NESTED_B');

      final fileLinkAsync = '${sandbox.documentsPath}/link_file_async.txt';
      final fileLinkSync = '${sandbox.documentsPath}/link_file_sync.txt';
      final dirLinkAsync = '${sandbox.documentsPath}/link_dir_async';
      final dirLinkSync = '${sandbox.documentsPath}/link_dir_sync';
      final danglingLinkAsync = '${sandbox.documentsPath}/dangling_async';
      final danglingLinkSync = '${sandbox.documentsPath}/dangling_sync';

      try {
        Link(fileLinkAsync).createSync(outsideFileA.path);
        Link(fileLinkSync).createSync(outsideFileB.path);
        Link(dirLinkAsync).createSync(outsideSubDirA.path);
        Link(dirLinkSync).createSync(outsideSubDirB.path);
        Link(danglingLinkAsync).createSync('${outsideDir.path}/missing_a');
        Link(danglingLinkSync).createSync('${outsideDir.path}/missing_b');
      } on FileSystemException {
        return;
      }

      // Async remove deletes only the link nodes
      await sandbox.remove('Documents/link_file_async.txt');
      await sandbox.remove('Documents/link_dir_async');
      await sandbox.remove('Documents/dangling_async');

      expect(FileSystemEntity.typeSync(fileLinkAsync, followLinks: false), FileSystemEntityType.notFound);
      expect(FileSystemEntity.typeSync(dirLinkAsync, followLinks: false), FileSystemEntityType.notFound);
      expect(FileSystemEntity.typeSync(danglingLinkAsync, followLinks: false), FileSystemEntityType.notFound);

      expect(outsideFileA.existsSync(), isTrue);
      expect(outsideFileA.readAsStringSync(), 'KEEP_A');
      expect(outsideSubDirA.existsSync(), isTrue);
      expect(outsideSubFileA.existsSync(), isTrue);
      expect(outsideSubFileA.readAsStringSync(), 'NESTED_A');

      // Sync removeSync deletes only the link nodes
      sandbox.removeSync('Documents/link_file_sync.txt');
      sandbox.removeSync('Documents/link_dir_sync');
      sandbox.removeSync('Documents/dangling_sync');

      expect(FileSystemEntity.typeSync(fileLinkSync, followLinks: false), FileSystemEntityType.notFound);
      expect(FileSystemEntity.typeSync(dirLinkSync, followLinks: false), FileSystemEntityType.notFound);
      expect(FileSystemEntity.typeSync(danglingLinkSync, followLinks: false), FileSystemEntityType.notFound);

      expect(outsideFileB.existsSync(), isTrue);
      expect(outsideFileB.readAsStringSync(), 'KEEP_B');
      expect(outsideSubDirB.existsSync(), isTrue);
      expect(outsideSubFileB.existsSync(), isTrue);
      expect(outsideSubFileB.readAsStringSync(), 'NESTED_B');
    });

    test('recursive directory remove / removeSync never follows nested external symlinks', () async {
      final outsideSub = Directory('${outsideDir.path}/precious')..createSync();
      final outsideSecret = File('${outsideSub.path}/secret.txt')
        ..writeAsStringSync('UNTOUCHED');

      await sandbox.writeAsString('Documents/folder_async/local.txt', 'bye');
      await sandbox.writeAsString('Documents/folder_sync/local.txt', 'bye');

      try {
        Link('${sandbox.documentsPath}/folder_async/ext_dir').createSync(outsideSub.path);
        Link('${sandbox.documentsPath}/folder_async/ext_file').createSync(outsideSecret.path);
        Link('${sandbox.documentsPath}/folder_sync/ext_dir').createSync(outsideSub.path);
        Link('${sandbox.documentsPath}/folder_sync/ext_file').createSync(outsideSecret.path);
      } on FileSystemException {
        return;
      }

      await sandbox.remove('Documents/folder_async');
      expect(Directory('${sandbox.documentsPath}/folder_async').existsSync(), isFalse);
      expect(outsideSub.existsSync(), isTrue);
      expect(outsideSecret.existsSync(), isTrue);
      expect(outsideSecret.readAsStringSync(), 'UNTOUCHED');

      sandbox.removeSync('Documents/folder_sync');
      expect(Directory('${sandbox.documentsPath}/folder_sync').existsSync(), isFalse);
      expect(outsideSub.existsSync(), isTrue);
      expect(outsideSecret.existsSync(), isTrue);
      expect(outsideSecret.readAsStringSync(), 'UNTOUCHED');
    });

    test('remove / removeSync still block deletion through an intermediate escaping symlink', () async {
      final outsideSecret = File('${outsideDir.path}/must_survive.txt')
        ..writeAsStringSync('SAFE');
      try {
        Link('${sandbox.documentsPath}/escape_dir').createSync(outsideDir.path);
      } on FileSystemException {
        return;
      }

      await expectLater(
        () => sandbox.remove('Documents/escape_dir/must_survive.txt'),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        () => sandbox.removeSync('Documents/escape_dir/must_survive.txt'),
        throwsA(isA<FileSystemException>()),
      );
      expect(outsideSecret.existsSync(), isTrue);
      expect(outsideSecret.readAsStringSync(), 'SAFE');
    });
  });
}
