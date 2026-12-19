import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

Directory _resolveAppRoot() {
  var dir = Directory.current.absolute;
  for (var i = 0; i < 6; i++) {
    if (File('${dir.path}/pubspec.yaml').existsSync() &&
        Directory('${dir.path}/ios').existsSync() &&
        Directory('${dir.path}/macos').existsSync() &&
        Directory('${dir.path}/android').existsSync()) {
      return dir;
    }
    final nestedApp = Directory('${dir.path}/app');
    if (File('${nestedApp.path}/pubspec.yaml').existsSync() &&
        Directory('${nestedApp.path}/ios').existsSync()) {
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

String _extractSwiftFunctionBody(String source, String signaturePrefix) {
  final start = source.indexOf(signaturePrefix);
  expect(
    start,
    isNot(-1),
    reason: '未找到 Swift 函数签名：$signaturePrefix',
  );
  final openBrace = source.indexOf('{', start);
  expect(openBrace, isNot(-1), reason: '未找到函数体起始大括号：$signaturePrefix');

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
  fail('Swift 函数体大括号未闭合：$signaturePrefix');
}

void main() {
  group('Native System Bridge (Phase 3-A) manifest & security guard', () {
    test('macOS Info.plist declares all 5 Phase 3-A TCC UsageDescription keys', () {
      final plist = _readAppFile('macos/Runner/Info.plist');
      const requiredKeys = <String>[
        'NSCalendarsUsageDescription',
        'NSCalendarsFullAccessUsageDescription',
        'NSRemindersUsageDescription',
        'NSRemindersFullAccessUsageDescription',
        'NSContactsUsageDescription',
      ];

      for (final key in requiredKeys) {
        final pattern = RegExp(
          '<key>$key</key>\\s*<string>([^<]+)</string>',
          multiLine: true,
        );
        final match = pattern.firstMatch(plist);
        expect(
          match,
          isNotNull,
          reason: 'macOS Info.plist 缺少 $key 权限用途说明（缺失将导致 TCC SIGABRT）',
        );
        expect(
          match!.group(1)!.trim(),
          isNotEmpty,
          reason: 'macOS Info.plist 中 $key 的说明文本不能为空',
        );
      }
    });

    test('AndroidManifest.xml declares biometric, calendar, and contacts permissions', () {
      final manifest = _readAppFile('android/app/src/main/AndroidManifest.xml');
      const requiredPermissions = <String>[
        'android.permission.USE_BIOMETRIC',
        'android.permission.READ_CALENDAR',
        'android.permission.WRITE_CALENDAR',
        'android.permission.READ_CONTACTS',
      ];

      for (final permission in requiredPermissions) {
        final pattern = RegExp(
          '<uses-permission\\s+android:name="$permission"\\s*/>',
        );
        expect(
          pattern.hasMatch(manifest),
          isTrue,
          reason: 'AndroidManifest.xml 缺少权限声明：$permission',
        );
      }
    });

    test('Android MiniAppSystemBridge guards SecurityException with permission_denied code', () {
      final ktSource = _readAppFile(
        'android/app/src/main/kotlin/dev/grassbag/grassbag/MiniAppSystemBridge.kt',
      );
      expect(
        ktSource.contains('is SecurityException'),
        isTrue,
        reason: 'MiniAppSystemBridge.kt 必须显式捕获并区分 SecurityException',
      );
      expect(
        ktSource.contains('"permission_denied"'),
        isTrue,
        reason: 'MiniAppSystemBridge.kt 捕获 SecurityException 时应返回明确错误码 permission_denied',
      );
    });

    for (final entry in <String, ({String path, String allowedRootsFn})>{
      'iOS': (
        path: 'ios/Runner/GrassBagIosBridge.swift',
        allowedRootsFn: 'gbDefaultPlayAudioAllowedLocalRoots()',
      ),
      'macOS': (
        path: 'macos/Runner/GrassBagMacBridge.swift',
        allowedRootsFn: 'gbDefaultMacAudioAllowedLocalRoots()',
      ),
    }.entries) {
      final platform = entry.key;
      final spec = entry.value;

      test('$platform loadVisionImageData enforces sandbox containment, symlink resolution, bounded read, and Base64 pre-check', () {
        final swiftSource = _readAppFile(spec.path);
        final fnBody = _extractSwiftFunctionBody(
          swiftSource,
          'private static func loadVisionImageData(',
        );

        final utf8CheckIdx = fnBody.indexOf('payload.utf8.count');
        final decodeIdx = fnBody.indexOf('Data(base64Encoded:');
        expect(
          utf8CheckIdx,
          isNot(-1),
          reason: '$platform loadVisionImageData 缺少 Base64 解码前 payload.utf8.count 长度预校验',
        );
        expect(
          decodeIdx,
          isNot(-1),
          reason: '$platform loadVisionImageData 缺少 Data(base64Encoded:) 调用',
        );
        expect(
          utf8CheckIdx,
          lessThan(decodeIdx),
          reason: '$platform Base64 预长度检查必须位于 Data(base64Encoded:) 之前以防 OOM',
        );

        expect(
          fnBody.contains('resolvingSymlinksInPath()'),
          isTrue,
          reason: '$platform loadVisionImageData 必须先解析符号链接（resolvingSymlinksInPath）',
        );
        expect(
          fnBody.contains('gbIsPathStrictlyInsideDirectory('),
          isTrue,
          reason: '$platform loadVisionImageData 必须复用 gbIsPathStrictlyInsideDirectory 校验沙盒路径',
        );
        expect(
          fnBody.contains(spec.allowedRootsFn),
          isTrue,
          reason: '$platform loadVisionImageData 必须校验路径位于允许的沙盒根目录（${spec.allowedRootsFn}）内',
        );
        expect(
          fnBody.contains('Self.readBoundedFileData('),
          isTrue,
          reason: '$platform loadVisionImageData 必须使用句柄流式限长读取 readBoundedFileData 防止 TOCTOU 与 OOM',
        );
        expect(
          fnBody.contains('Data(contentsOf:'),
          isFalse,
          reason: '$platform loadVisionImageData 禁止直接调用无界 Data(contentsOf:)',
        );
      });

      test('$platform EventKit validates event.url via gbValidateExternalOpenUrl and short-circuits empty calendarIds matches', () {
        final swiftSource = _readAppFile(spec.path);

        final createEventBody = _extractSwiftFunctionBody(
          swiftSource,
          'private func handleCalendarCreateEvent(',
        );
        expect(
          createEventBody.contains('gbValidateExternalOpenUrl('),
          isTrue,
          reason: '$platform handleCalendarCreateEvent 写入 event.url 前必须经 gbValidateExternalOpenUrl 校验协议白名单',
        );
        expect(
          createEventBody.contains('URL(string: u)'),
          isFalse,
          reason: '$platform handleCalendarCreateEvent 不得绕过协议白名单直接写入 URL(string:)',
        );

        final listEventsBody = _extractSwiftFunctionBody(
          swiftSource,
          'private func handleCalendarListEvents(',
        );
        expect(
          listEventsBody.contains('guard !matchedCalendars.isEmpty else'),
          isTrue,
          reason: '$platform handleCalendarListEvents 过滤 calendarIds 无匹配时必须直接短路返回空数组',
        );
        expect(
          listEventsBody.indexOf('guard !matchedCalendars.isEmpty else'),
          lessThan(listEventsBody.indexOf('predicateForEvents(')),
          reason: '$platform handleCalendarListEvents 空匹配短路必须位于 predicateForEvents 之前',
        );

        final listRemindersBody = _extractSwiftFunctionBody(
          swiftSource,
          'private func handleReminderList(',
        );
        expect(
          listRemindersBody.contains('guard !matchedCalendars.isEmpty else'),
          isTrue,
          reason: '$platform handleReminderList 过滤 calendarIds 无匹配时必须直接短路返回空数组',
        );
        expect(
          listRemindersBody.indexOf('guard !matchedCalendars.isEmpty else'),
          lessThan(listRemindersBody.indexOf('predicateForReminders(')),
          reason: '$platform handleReminderList 空匹配短路必须位于 EventKit reminder predicate 之前',
        );
      });
    }
  });
}
