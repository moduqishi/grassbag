import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

Directory _resolveAppRoot() {
  var dir = Directory.current.absolute;
  for (var i = 0; i < 6; i++) {
    if (File('${dir.path}/pubspec.yaml').existsSync() &&
        Directory('${dir.path}/android').existsSync()) {
      return dir;
    }
    final nestedApp = Directory('${dir.path}/app');
    if (File('${nestedApp.path}/pubspec.yaml').existsSync() &&
        Directory('${nestedApp.path}/android').existsSync()) {
      return nestedApp;
    }
    final parent = dir.parent;
    if (parent.path == dir.path) break;
    dir = parent;
  }
  fail('无法定位 Flutter app 根目录（当前工作目录：${Directory.current.path}）');
}

String _readAppFile(String relativePath) {
  final file = File('${_resolveAppRoot().path}/$relativePath');
  expect(
    file.existsSync(),
    isTrue,
    reason: '缺少预期文件：$relativePath',
  );
  return file.readAsStringSync();
}

String _extractBracedBlock(String source, String anchor) {
  final start = source.indexOf(anchor);
  expect(
    start,
    isNot(-1),
    reason: '未找到目标代码块锚点：$anchor',
  );
  final openBrace = source.indexOf('{', start);
  expect(openBrace, isNot(-1), reason: '未找到代码块起始大括号：$anchor');

  var depth = 0;
  for (var i = openBrace; i < source.length; i++) {
    final ch = source[i];
    if (ch == '{') {
      depth++;
    } else if (ch == '}') {
      depth--;
      if (depth == 0) {
        return source.substring(start, i + 1);
      }
    }
  }
  fail('代码块大括号未闭合：$anchor');
}

void main() {
  const runtimeControllerPath =
      'android/app/src/main/kotlin/dev/grassbag/grassbag/RuntimeController.kt';
  const bridgePluginPath =
      'android/app/src/main/kotlin/dev/grassbag/grassbag/GrassBagBridgePlugin.kt';

  group('Android Backup Security Guard (R27-A3 / Issue #461)', () {
    test('RuntimeController.resolveSafeBackupFile enforces canonical sandbox, .gbag.enc suffix, and no-symlink regular file', () {
      final kt = _readAppFile(runtimeControllerPath);
      final fnBody = _extractBracedBlock(
        kt,
        'internal fun resolveSafeBackupFile(rawPath: String, allowImportCache: Boolean = false): File?',
      );

      expect(
        fnBody.contains('.endsWith(".gbag.enc")'),
        isTrue,
        reason: 'resolveSafeBackupFile 必须强制校验 .gbag.enc 后缀',
      );
      expect(
        fnBody.contains('Os.lstat('),
        isTrue,
        reason: 'resolveSafeBackupFile 必须使用 Os.lstat 在不跟随符号链接的情况下校验文件属性',
      );
      expect(
        fnBody.contains('OsConstants.S_ISLNK('),
        isTrue,
        reason: 'resolveSafeBackupFile 必须显式拒绝符号链接（S_ISLNK）',
      );
      expect(
        fnBody.contains('OsConstants.S_ISREG('),
        isTrue,
        reason: 'resolveSafeBackupFile 必须强制校验目标为普通文件（S_ISREG）',
      );
      expect(
        fnBody.contains('canonicalFile'),
        isTrue,
        reason: 'resolveSafeBackupFile 必须解析 canonicalFile 防范路径穿越与父目录符号链接逃逸',
      );
      expect(
        fnBody.contains('backupStorageDir().canonicalFile'),
        isTrue,
        reason: 'resolveSafeBackupFile 必须将 backupStorageDir() 作为白名单根目录',
      );
      expect(
        fnBody.contains('backupImportCacheDir().canonicalFile'),
        isTrue,
        reason: 'resolveSafeBackupFile 在 allowImportCache=true 时必须仅放行 cacheDir/backup_import 白名单目录',
      );
      expect(
        fnBody.contains('startsWith(rootPath + File.separator)'),
        isTrue,
        reason: 'resolveSafeBackupFile 必须使用 rootPath + File.separator 严格边界校验，防止前缀碰撞绕过',
      );
      expect(
        kt.contains('File(ctx.cacheDir, "backup_import")'),
        isTrue,
        reason: 'backupImportCacheDir 必须指向 ctx.cacheDir/backup_import 专用导入缓存目录',
      );
    });

    test('GrassBagBridgePlugin runtime.shareBackupFile uses resolveSafeBackupFile(allowImportCache = false) and prepareSafeBackupShareFile with .gbag.enc guard', () {
      final kt = _readAppFile(bridgePluginPath);
      final handlerBody = _extractBracedBlock(kt, '"runtime.shareBackupFile" ->');
      final prepareBody = _extractBracedBlock(
        kt,
        'internal fun prepareSafeBackupShareFile(',
      );

      expect(
        handlerBody.contains('resolveSafeBackupFile(path, allowImportCache = false)'),
        isTrue,
        reason: 'runtime.shareBackupFile 必须通过 resolveSafeBackupFile(path, allowImportCache = false) 严格限定在 backupStorageDir() 内',
      );
      expect(
        handlerBody.contains('File(path)'),
        isFalse,
        reason: 'runtime.shareBackupFile 禁止直接实例化未校验的 File(path) 以防任意私有文件外泄',
      );
      expect(
        handlerBody.contains('prepareSafeBackupShareFile('),
        isTrue,
        reason: 'runtime.shareBackupFile 必须通过 prepareSafeBackupShareFile 安全落盘分享副本',
      );
      expect(
        prepareBody.contains('.endsWith(".gbag.enc")'),
        isTrue,
        reason: 'prepareSafeBackupShareFile 必须强制校验分享目标文件名具备 .gbag.enc 后缀',
      );
    });

    test('RuntimeController.readAndVerifyBackupArchive enforces path whitelist, MAX_BACKUP_ENTRIES = 4096, and per-entry/total size caps', () {
      final kt = _readAppFile(runtimeControllerPath);

      expect(
        kt.contains('internal const val MAX_BACKUP_ENTRIES = 4096'),
        isTrue,
        reason: 'RuntimeController 必须定义 MAX_BACKUP_ENTRIES = 4096 防范 ZIP 条目炸弹 DoS',
      );
      expect(
        kt.contains('internal const val MAX_BACKUP_SINGLE_ENTRY_BYTES'),
        isTrue,
        reason: 'RuntimeController 必须定义单条目解压体积上限 MAX_BACKUP_SINGLE_ENTRY_BYTES',
      );

      final readBody = _extractBracedBlock(
        kt,
        'private fun readAndVerifyBackupArchive(filePath: String, passphrase: String)',
      );
      expect(
        readBody.contains('resolveSafeBackupFile(filePath, allowImportCache = true)'),
        isTrue,
        reason: 'readAndVerifyBackupArchive 必须经 resolveSafeBackupFile(filePath, allowImportCache = true) 校验白名单路径',
      );
      expect(
        readBody.contains('File(filePath)'),
        isFalse,
        reason: 'readAndVerifyBackupArchive 禁止直接读取未校验的 File(filePath)',
      );
      expect(
        readBody.contains('entryCount > MAX_BACKUP_ENTRIES'),
        isTrue,
        reason: 'readAndVerifyBackupArchive 必须在解压循环中检查 entryCount > MAX_BACKUP_ENTRIES 并 fail-closed 抛异常',
      );
      expect(
        readBody.contains('entryDecoded > maxEntryBytes'),
        isTrue,
        reason: 'readAndVerifyBackupArchive 必须在读取条目流时检查单条目大小上限并 fail-closed 抛异常',
      );
      expect(
        readBody.contains('totalDecoded > maxRestoreBytes'),
        isTrue,
        reason: 'readAndVerifyBackupArchive 必须检查总解压体积上限并 fail-closed 抛异常',
      );

      final previewBody = _extractBracedBlock(
        kt,
        'fun previewEncryptedBackup(filePath: String, passphrase: String)',
      );
      expect(
        previewBody.contains('File(filePath)'),
        isFalse,
        reason: 'previewEncryptedBackup 不应直接访问未校验的 File(filePath)',
      );
    });

    test('RuntimeController.restoreEncryptedBackup validates customRuntimeMirrorUrl as strict https non-SSRF URL', () {
      final kt = _readAppFile(runtimeControllerPath);

      final validateBody = _extractBracedBlock(
        kt,
        'internal fun validateRestoredRuntimeMirrorUrl(rawUrl: String): String?',
      );
      expect(
        validateBody.contains('containsControlChar(rawUrl)'),
        isTrue,
        reason: 'validateRestoredRuntimeMirrorUrl 必须拒绝控制字符',
      );
      expect(
        validateBody.contains('parsed.protocol.equals("https", ignoreCase = true)'),
        isTrue,
        reason: 'validateRestoredRuntimeMirrorUrl 必须强制要求 https:// 协议',
      );
      final downloadTargetCall = RegExp(
        r'validateHttpDownloadTarget\s*\(([^)]*)\)',
        dotAll: true,
      ).firstMatch(validateBody);
      expect(
        downloadTargetCall,
        isNotNull,
        reason: 'validateRestoredRuntimeMirrorUrl 必须调用 validateHttpDownloadTarget 校验目标 URL',
      );
      final callArgs = downloadTargetCall!.group(1) ?? '';
      expect(
        RegExp(r'\ballowLoopback\s*=\s*false\b').hasMatch(callArgs),
        isTrue,
        reason: 'validateRestoredRuntimeMirrorUrl 调用 validateHttpDownloadTarget 时必须强制传入 allowLoopback = false',
      );
      expect(
        RegExp(r'\ballowPrivate\s*=\s*false\b').hasMatch(callArgs),
        isTrue,
        reason: 'validateRestoredRuntimeMirrorUrl 调用 validateHttpDownloadTarget 时必须强制传入 allowPrivate = false',
      );
      expect(
        validateBody.contains('HostClassification.PUBLIC_OR_OTHER'),
        isTrue,
        reason: 'validateRestoredRuntimeMirrorUrl 仅允许 PUBLIC_OR_OTHER 分类主机',
      );

      final restoreBody = _extractBracedBlock(
        kt,
        'fun restoreEncryptedBackup(filePath: String, passphrase: String, done: (Map<String, Any?>) -> Unit)',
      );
      expect(
        restoreBody.contains('validateRestoredRuntimeMirrorUrl(mirror)'),
        isTrue,
        reason: 'restoreEncryptedBackup 恢复 customRuntimeMirrorUrl 前必须经 validateRestoredRuntimeMirrorUrl 校验',
      );
      expect(
        restoreBody.contains('cur.put("customRuntimeMirrorUrl", mirror)'),
        isFalse,
        reason: 'restoreEncryptedBackup 禁止将未校验的 mirror 直接持久化到 runtime-state.json',
      );
      expect(
        restoreBody.contains('Log.w(TAG,'),
        isTrue,
        reason: 'restoreEncryptedBackup 忽略非法 customRuntimeMirrorUrl 时必须记录日志',
      );
    });
  });
}
