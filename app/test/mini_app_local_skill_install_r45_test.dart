import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/kernel/dsh/dsh_runtime_descriptor.dart';
import 'package:grassbag/ui_adapter/mini_app_ai_skill.dart';
import 'package:grassbag/ui_adapter/mini_app_io_io.dart';

bool _tryCreateLink(Link link, String target) {
  try {
    link.createSync(target);
    return true;
  } on FileSystemException {
    // Symlink creation may require elevated privileges on some Windows setups.
    return false;
  }
}

void main() {
  group('DshRuntimeDescriptor.resolveLocalBaseDir', () {
    test('prioritizes DSH_HOME over HOME and USERPROFILE', () {
      expect(
        DshRuntimeDescriptor.resolveLocalBaseDir(
          environment: const <String, String>{
            'DSH_HOME': '/custom/dsh-home',
            'HOME': '/Users/alice',
            'USERPROFILE': r'C:\Users\alice',
          },
        ),
        '/custom/dsh-home',
      );
    });

    test('falls back to HOME/.dsh and USERPROFILE\\.dsh when DSH_HOME is blank', () {
      expect(
        DshRuntimeDescriptor.resolveLocalBaseDir(
          environment: const <String, String>{
            'DSH_HOME': '   ',
            'HOME': '/Users/alice/',
          },
        ),
        '/Users/alice/.dsh',
      );
      expect(
        DshRuntimeDescriptor.resolveLocalBaseDir(
          environment: const <String, String>{
            'HOME': '',
            'USERPROFILE': r'C:\Users\alice\',
          },
        ),
        r'C:\Users\alice\.dsh',
      );
      expect(
        DshRuntimeDescriptor.resolveLocalBaseDir(
          environment: const <String, String>{
            'USERPROFILE': r'C:\',
          },
        ),
        r'C:\.dsh',
      );
      expect(
        DshRuntimeDescriptor.resolveLocalBaseDir(
          environment: const <String, String>{
            'HOME': '/',
          },
        ),
        '/.dsh',
      );
    });

    test('rejects missing, empty, relative, and NUL-containing paths fail-closed', () {
      expect(DshRuntimeDescriptor.resolveLocalBaseDir(), isNull);
      expect(
        DshRuntimeDescriptor.resolveLocalBaseDir(environment: const {}),
        isNull,
      );
      expect(
        DshRuntimeDescriptor.resolveLocalBaseDir(
          environment: const {'DSH_HOME': 'relative/dsh', 'HOME': '/Users/alice'},
        ),
        isNull,
      );
      expect(
        DshRuntimeDescriptor.resolveLocalBaseDir(
          environment: const {'DSH_HOME': '/tmp/bad\u0000dsh', 'HOME': '/Users/alice'},
        ),
        isNull,
      );
      expect(
        DshRuntimeDescriptor.resolveLocalBaseDir(
          environment: const {'HOME': 'relative/home'},
        ),
        isNull,
      );
      expect(
        DshRuntimeDescriptor.resolveLocalBaseDir(
          environment: const {'HOME': '/Users/alice\u0000evil'},
        ),
        isNull,
      );
      expect(
        DshRuntimeDescriptor.resolveLocalBaseDir(
          environment: const {'USERPROFILE': r'Users\relative'},
        ),
        isNull,
      );
    });
  });

  group('miniAppInstallLocalSkill & GbMiniAppAiSkill.installToLocalDsh hardening', () {
    late Directory tempRoot;

    setUp(() {
      tempRoot = Directory.systemTemp.createTempSync('gb_r45_skill_install_');
    });

    tearDown(() {
      if (tempRoot.existsSync()) {
        tempRoot.deleteSync(recursive: true);
      }
    });

    test('installs into a clean baseDir and atomically overwrites regular SKILL.md without temp leftovers', () async {
      final baseDir = '${tempRoot.path}/custom_kernel_base';
      final first = await miniAppInstallLocalSkill(
        baseDir: baseDir,
        skillName: 'grassbag-miniapp-builder',
        markdown: '# v1\ninitial skill body\n',
      );

      expect(first.ok, isTrue, reason: first.error);
      expect(first.error, isNull);
      expect(first.path, endsWith('/skills/grassbag-miniapp-builder/SKILL.md'));
      expect(File(first.path).readAsStringSync(), '# v1\ninitial skill body\n');
      expect(
        FileSystemEntity.typeSync(first.path, followLinks: false),
        FileSystemEntityType.file,
      );

      final second = await miniAppInstallLocalSkill(
        baseDir: baseDir,
        skillName: 'grassbag-miniapp-builder',
        markdown: '# v2\nupdated skill body\n',
      );

      expect(second.ok, isTrue, reason: second.error);
      expect(second.path, first.path);
      expect(File(second.path).readAsStringSync(), '# v2\nupdated skill body\n');

      final entries = Directory(File(second.path).parent.path).listSync();
      expect(
        entries.map((e) => e.uri.pathSegments.last).toList(),
        <String>['SKILL.md'],
      );
    });

    test('GbMiniAppAiSkill.installToLocalDsh and miniAppInstallLocalDshSkill honor DSH_HOME precedence and HOME fallback', () async {
      final dshHomeDir = '${tempRoot.path}/explicit_dsh_home';
      final homeDir = '${tempRoot.path}/user_home';

      final dshRes = await GbMiniAppAiSkill.installToLocalDsh(
        environment: <String, String>{
          'DSH_HOME': dshHomeDir,
          'HOME': homeDir,
        },
      );
      expect(dshRes.ok, isTrue, reason: dshRes.error);
      expect(
        File('$dshHomeDir/skills/${GbMiniAppAiSkill.skillName}/SKILL.md').existsSync(),
        isTrue,
      );
      expect(
        File('$homeDir/.dsh/skills/${GbMiniAppAiSkill.skillName}/SKILL.md').existsSync(),
        isFalse,
      );

      final fallbackRes = await miniAppInstallLocalDshSkill(
        skillName: 'custom-skill_1',
        markdown: '# fallback',
        environment: <String, String>{
          'DSH_HOME': '',
          'HOME': homeDir,
        },
      );
      expect(fallbackRes.ok, isTrue, reason: fallbackRes.error);
      expect(
        File('$homeDir/.dsh/skills/custom-skill_1/SKILL.md').readAsStringSync(),
        '# fallback',
      );

      final invalidEnvRes = await GbMiniAppAiSkill.installToLocalDsh(
        environment: const <String, String>{
          'DSH_HOME': 'relative/path',
          'HOME': '/Users/valid',
        },
      );
      expect(invalidEnvRes.ok, isFalse);
      expect(invalidEnvRes.error, isNotNull);
    });

    test('rejects empty, relative, NUL, parent-traversal, and invalid skillName inputs', () async {
      final invalidBaseDirs = <String>[
        '',
        '   ',
        'relative/dsh',
        './dsh',
        '${tempRoot.path}/bad\u0000dir',
        '${tempRoot.path}/a/../b',
      ];
      for (final badBase in invalidBaseDirs) {
        final res = await miniAppInstallLocalSkill(
          baseDir: badBase,
          skillName: 'valid-skill',
          markdown: '# test',
        );
        expect(res.ok, isFalse, reason: 'Expected rejection for baseDir="$badBase"');
        expect(res.error, isNotNull);
      }

      for (final badName in const <String>['', '///', '...', 'bad\u0000name']) {
        final res = await miniAppInstallLocalSkill(
          baseDir: '${tempRoot.path}/good_base',
          skillName: badName,
          markdown: '# test',
        );
        expect(res.ok, isFalse, reason: 'Expected rejection for skillName="$badName"');
      }

      final fileAsBase = File('${tempRoot.path}/not_a_dir')..writeAsStringSync('x');
      final fileBaseRes = await miniAppInstallLocalSkill(
        baseDir: fileAsBase.path,
        skillName: 'valid-skill',
        markdown: '# test',
      );
      expect(fileBaseRes.ok, isFalse);
    });

    test('rejects symlink baseDir and symlink parent chain escaping outside root', () async {
      final outside = Directory('${tempRoot.path}/outside_target')..createSync();
      final baseLink = Link('${tempRoot.path}/linked_base');
      final parentLink = Link('${tempRoot.path}/linked_parent');
      if (!_tryCreateLink(baseLink, outside.path) ||
          !_tryCreateLink(parentLink, outside.path)) {
        return;
      }

      final baseRes = await miniAppInstallLocalSkill(
        baseDir: baseLink.path,
        skillName: 'escaped-skill',
        markdown: '# pwned',
      );
      expect(baseRes.ok, isFalse);
      expect(baseRes.error, contains('符号链接'));
      expect(Directory('${outside.path}/skills').existsSync(), isFalse);

      final parentRes = await miniAppInstallLocalSkill(
        baseDir: '${parentLink.path}/nested_dsh',
        skillName: 'escaped-skill',
        markdown: '# pwned',
      );
      expect(parentRes.ok, isFalse);
      expect(parentRes.error, contains('符号链接'));
      expect(Directory('${outside.path}/nested_dsh').existsSync(), isFalse);
    });

    test('rejects symlink skills directory', () async {
      final baseDir = Directory('${tempRoot.path}/base_skills_link')..createSync();
      final outside = Directory('${tempRoot.path}/outside_skills')..createSync();
      final skillsLink = Link('${baseDir.path}/skills');
      if (!_tryCreateLink(skillsLink, outside.path)) return;

      final res = await miniAppInstallLocalSkill(
        baseDir: baseDir.path,
        skillName: 'grassbag-miniapp-builder',
        markdown: '# pwned',
      );
      expect(res.ok, isFalse);
      expect(res.error, contains('符号链接'));
      expect(Directory('${outside.path}/grassbag-miniapp-builder').existsSync(), isFalse);
    });

    test('rejects symlink skills/<name> directory', () async {
      final baseDir = Directory('${tempRoot.path}/base_skill_dir_link')..createSync();
      Directory('${baseDir.path}/skills').createSync();
      final outside = Directory('${tempRoot.path}/outside_skill_dir')..createSync();
      final skillDirLink = Link('${baseDir.path}/skills/grassbag-miniapp-builder');
      if (!_tryCreateLink(skillDirLink, outside.path)) return;

      final res = await miniAppInstallLocalSkill(
        baseDir: baseDir.path,
        skillName: 'grassbag-miniapp-builder',
        markdown: '# pwned',
      );
      expect(res.ok, isFalse);
      expect(res.error, contains('符号链接'));
      expect(File('${outside.path}/SKILL.md').existsSync(), isFalse);
    });

    test('rejects symlink SKILL.md (both existing target and dangling link) without mutating target or leaving temp files', () async {
      final baseDir = Directory('${tempRoot.path}/base_file_link')..createSync();
      final skillDir = Directory('${baseDir.path}/skills/grassbag-miniapp-builder')
        ..createSync(recursive: true);

      final sensitiveFile = File('${tempRoot.path}/sensitive.txt')
        ..writeAsStringSync('DO_NOT_OVERWRITE');
      final skillMdLink = Link('${skillDir.path}/SKILL.md');
      if (!_tryCreateLink(skillMdLink, sensitiveFile.path)) return;

      final existingLinkRes = await miniAppInstallLocalSkill(
        baseDir: baseDir.path,
        skillName: 'grassbag-miniapp-builder',
        markdown: '# overwritten',
      );
      expect(existingLinkRes.ok, isFalse);
      expect(existingLinkRes.error, contains('符号链接'));
      expect(sensitiveFile.readAsStringSync(), 'DO_NOT_OVERWRITE');
      expect(
        skillDir.listSync().map((e) => e.uri.pathSegments.last).toList(),
        <String>['SKILL.md'],
      );

      // Now test dangling symlink SKILL.md
      skillMdLink.deleteSync();
      final danglingTarget = '${tempRoot.path}/nonexistent_outside_file.txt';
      skillMdLink.createSync(danglingTarget);

      final danglingRes = await miniAppInstallLocalSkill(
        baseDir: baseDir.path,
        skillName: 'grassbag-miniapp-builder',
        markdown: '# created-outside',
      );
      expect(danglingRes.ok, isFalse);
      expect(danglingRes.error, contains('符号链接'));
      expect(File(danglingTarget).existsSync(), isFalse);
      expect(
        skillDir.listSync().map((e) => e.uri.pathSegments.last).toList(),
        <String>['SKILL.md'],
      );
    });
  });
}
