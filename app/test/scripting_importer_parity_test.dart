import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' show Locale;

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/ui/common/archive_preview_utils.dart';
import 'package:grassbag/ui_adapter/mini_app_io.dart';
import 'package:grassbag/ui_adapter/scripting_modules.dart';
import 'package:grassbag/ui_adapter/scripting_package_importer.dart';
import 'package:grassbag/ui_adapter/scripting_parser.dart';

const String _minimalTsx = '''
import { Text } from "scripting";
export default function App() {
  return <Text>Parity Ready</Text>;
}
''';

Uint8List _utf8(String s) => Uint8List.fromList(utf8.encode(s));

Uint8List _zipOf(Map<String, Object> entries) =>
    ScriptingPackageImporter.buildStoredZip(<String, Uint8List>{
      for (final e in entries.entries)
        e.key: e.value is Uint8List ? e.value as Uint8List : _utf8(e.value as String),
    });

Uint8List _encodeUtf16LeWithBom(String text) {
  final units = text.codeUnits;
  final out = Uint8List(2 + units.length * 2);
  out[0] = 0xFF;
  out[1] = 0xFE;
  for (var i = 0; i < units.length; i++) {
    out[2 + i * 2] = units[i] & 0xFF;
    out[2 + i * 2 + 1] = (units[i] >> 8) & 0xFF;
  }
  return out;
}

Uint8List _encodeUtf16BeWithBom(String text) {
  final units = text.codeUnits;
  final out = Uint8List(2 + units.length * 2);
  out[0] = 0xFE;
  out[1] = 0xFF;
  for (var i = 0; i < units.length; i++) {
    out[2 + i * 2] = (units[i] >> 8) & 0xFF;
    out[2 + i * 2 + 1] = units[i] & 0xFF;
  }
  return out;
}

void main() {
  group('1. Exact theme colors & full script.json metadata retention', () {
    test('preserves exact #RRGGBB, rgba(), and SwiftUI color names without bucket loss', () {
      for (final color in <String>[
        '#FF6B35',
        '#0EA5E9',
        '#f60',
        'rgba(255, 45, 85, 0.85)',
        'systemBlue',
        'systemPink',
        'mint',
      ]) {
        final zip = _zipOf({
          'Demo/script.json': jsonEncode({
            'name': 'ColorTest',
            'color': color,
            'version': '1.2.3',
          }),
          'Demo/index.tsx': _minimalTsx,
        });
        final res = ScriptingPackageImporter.importFromArchiveBytes(zip);
        expect(res.ok, isTrue, reason: 'color=$color errors=${res.errors}');
        final pkg = res.package!;
        expect(pkg.accent, equals(color));
        expect(pkg.scriptingMeta['color'], equals(color));
        expect(ScriptingPackageImporter.buildScriptJson(pkg)['color'], equals(color));
      }

      // Backward compatibility for legacy bucket aliases
      expect(ScriptingPackageImporter.legacyAccentBucket('#34C759'), equals('emerald'));
      expect(ScriptingPackageImporter.legacyAccentBucket('#FF3B30'), equals('rose'));
      expect(ScriptingPackageImporter.legacyAccentBucket('systemBlue'), equals('teal'));
    });

    test('parses and round-trips remoteResource, contributors, runInBackground, intentInputTypes & author details', () {
      final manifest = <String, dynamic>{
        'id': 'weather-pro',
        'name': 'Weather Pro',
        'description': 'Official Scripting package',
        'version': '3.4.0',
        'icon': 'cloud.sun.fill',
        'color': '#1D4ED8',
        'author': {
          'name': 'Alice',
          'email': 'alice@example.com',
          'homepage': 'https://example.com/alice',
        },
        'contributors': [
          {'name': 'Bob', 'email': 'bob@example.com', 'homepage': 'https://bob.dev'},
          'Charlie',
        ],
        'remoteResource': {
          'url': 'https://cdn.example.com/weather-pro.scripting',
          'autoUpdateInterval': 86400,
          'hash': 'sha256:abcdef',
        },
        'runInBackground': true,
        'intentInputTypes': ['text', 'url', 'image'],
      };

      final zip = _zipOf({
        'WeatherPro/script.json': jsonEncode(manifest),
        'WeatherPro/index.tsx': _minimalTsx,
      });

      final imported = ScriptingPackageImporter.importFromArchiveBytes(zip);
      expect(imported.ok, isTrue, reason: '${imported.errors}');
      final pkg = imported.package!;
      final meta = ScriptingPackageImporter.parsePackageMetadata(pkg);

      expect(meta.rawColor, equals('#1D4ED8'));
      expect(meta.accentBucket, equals('indigo'));
      expect(meta.remoteResource, isNotNull);
      expect(meta.remoteResource!.url, equals('https://cdn.example.com/weather-pro.scripting'));
      expect(meta.remoteResource!.autoUpdateInterval, equals(86400));
      expect(meta.remoteResource!.hash, equals('sha256:abcdef'));
      expect(meta.contributors.length, equals(2));
      expect(meta.contributors[0].name, equals('Bob'));
      expect(meta.contributors[0].email, equals('bob@example.com'));
      expect(meta.contributors[1].name, equals('Charlie'));
      expect(meta.runInBackground, isTrue);
      expect(meta.intentInputTypes, equals(['text', 'url', 'image']));
      expect(meta.author?.name, equals('Alice'));
      expect(meta.author?.email, equals('alice@example.com'));

      // Round-trip through .scripting ZIP export -> re-import
      final exportedBytes = ScriptingPackageImporter.exportAsScriptingZipBytes(pkg);
      final reimported = ScriptingPackageImporter.importFromArchiveBytes(exportedBytes);
      expect(reimported.ok, isTrue);
      final restoredMeta = ScriptingPackageImporter.parsePackageMetadata(reimported.package!);
      expect(restoredMeta.rawColor, equals('#1D4ED8'));
      expect(restoredMeta.remoteResource?.url, equals('https://cdn.example.com/weather-pro.scripting'));
      expect(restoredMeta.remoteResource?.autoUpdateInterval, equals(86400));
      expect(restoredMeta.contributors.map((c) => c.name).toList(), equals(['Bob', 'Charlie']));
      expect(restoredMeta.runInBackground, isTrue);
      expect(restoredMeta.intentInputTypes, equals(['text', 'url', 'image']));
      expect(restoredMeta.author?.email, equals('alice@example.com'));
      expect(restoredMeta.author?.homepage, equals('https://example.com/alice'));
    });
  });

  group('2. Dynamic Locale resolution & L10n dictionary extraction', () {
    test('resolves localizedNames/localizedDescriptions according to device Locale priority', () {
      final zip = _zipOf({
        'App/script.json': jsonEncode({
          'name': 'Fallback App',
          'localizedNames': {
            'en': 'Weather App',
            'en-GB': 'Weather UK',
            'zh-Hans': '天气助手',
            'zh-Hant': '天氣助手',
            'ja': '天気アプリ',
            'ja-JP': '天気アプリ(日本)',
          },
          'localizedDescriptions': {
            'en': 'English desc',
            'zh-Hans': '简体中文描述',
            'zh-Hant': '繁體中文描述',
            'ja': '日本語の説明',
          },
        }),
        'App/index.tsx': _minimalTsx,
      });

      final enGb = ScriptingPackageImporter.importFromArchiveBytes(
        zip,
        locale: const Locale('en', 'GB'),
      ).package!;
      expect(enGb.name, equals('Weather UK'));
      expect(enGb.subtitle, equals('English desc'));

      final jaJp = ScriptingPackageImporter.importFromArchiveBytes(
        zip,
        locale: const Locale('ja', 'JP'),
      ).package!;
      expect(jaJp.name, equals('天気アプリ(日本)'));
      expect(jaJp.subtitle, equals('日本語の説明'));

      final zhTw = ScriptingPackageImporter.importFromArchiveBytes(
        zip,
        locale: const Locale.fromSubtags(
          languageCode: 'zh',
          scriptCode: 'Hant',
          countryCode: 'TW',
        ),
      ).package!;
      expect(zhTw.name, equals('天氣助手'));
      expect(zhTw.subtitle, equals('繁體中文描述'));

      // Unknown locale falls back to `en` rather than hardcoded `zh`
      final deDe = ScriptingPackageImporter.importFromArchiveBytes(
        zip,
        locale: const Locale('de', 'DE'),
      ).package!;
      expect(deDe.name, equals('Weather App'));
      expect(deDe.subtitle, equals('English desc'));

      // When `en` is absent, falls back to first available key
      expect(
        ScriptingPackageImporter.resolveLocalizedField(
          const {'ko': '날씨', 'fr': 'Météo'},
          'Fallback',
          locale: const Locale('de', 'DE'),
        ),
        equals('날씨'),
      );
    });

    test('extracts l10n.json (locale-keyed & key-first), strings/*.json, locales/*.json, and *.lproj/Localizable.strings', () {
      const localizableEn = '''
/* Main screen strings */
"greeting" = "Hello, %@!";
// Escaped characters & unicode
"multiline" = "Line1\\nLine2 \\"ok\\" \\U2728";
plain_key = "Plain";
''';
      const localizableJa = '''
"greeting" = "こんにちは、%@！";
''';

      final files = <String, String>{
        'index.tsx': _minimalTsx,
        'l10n.json': jsonEncode({
          'en': {
            'app': {'title': 'Notes'},
            'only_en': 'Fallback English',
          },
          'zh-Hans': {
            'app': {'title': '笔记'},
          },
        }),
        'strings/en.json': jsonEncode({'save': 'Save', 'welcome': 'Hi {name}'}),
        'strings/zh-Hans.json': jsonEncode({'save': '保存', 'welcome': '你好 {{name}}'}),
        'locales/ja/settings.json': jsonEncode({'theme': 'テーマ'}),
        'en.lproj/Localizable.strings': localizableEn,
        'ja.lproj/Localizable.strings': localizableJa,
      };

      // Parse Localizable.strings directly
      final parsedStrings = ScriptingPackageImporter.parseLocalizableStrings(localizableEn);
      expect(parsedStrings['greeting'], equals('Hello, %@!'));
      expect(parsedStrings['multiline'], equals('Line1\nLine2 "ok" ✨'));
      expect(parsedStrings['plain_key'], equals('Plain'));

      // Extract for zh-CN -> matches zh-Hans with `en` fallback for missing keys
      final zhBundle = ScriptingPackageImporter.extractL10nBundle(
        files,
        locale: const Locale('zh', 'CN'),
      );
      expect(zhBundle.resolvedLocale, equals('zh-Hans'));
      expect(zhBundle.strings['app.title'], equals('笔记'));
      expect(zhBundle.strings['save'], equals('保存'));
      expect(zhBundle.strings['only_en'], equals('Fallback English'));
      expect(zhBundle.translate('welcome', args: {'name': 'GrassBag'}), equals('你好 GrassBag'));

      // Extract for ja-JP -> matches ja with `en` fallback
      final jaBundle = ScriptingPackageImporter.extractL10nBundle(
        files,
        locale: const Locale('ja', 'JP'),
      );
      expect(jaBundle.resolvedLocale, equals('ja'));
      expect(jaBundle.strings['settings.theme'], equals('テーマ'));
      expect(
        jaBundle.translate('greeting', positionalArgs: ['太郎']),
        equals('こんにちは、太郎！'),
      );
      expect(jaBundle.strings['only_en'], equals('Fallback English'));

      // Key-first l10n.json shape
      final keyFirst = ScriptingPackageImporter.extractL10nBundle(
        {
          'l10n.json': jsonEncode({
            'confirm': {'en': 'Confirm', 'fr': 'Confirmer'},
            'cancel': {'en': 'Cancel', 'fr': 'Annuler'},
          }),
        },
        locale: const Locale('fr', 'FR'),
      );
      expect(keyFirst.resolvedLocale, equals('fr'));
      expect(keyFirst.strings['confirm'], equals('Confirmer'));
      expect(keyFirst.strings['cancel'], equals('Annuler'));

      // Verify _gbL10n is exposed on imported package metadata and stripped from buildScriptJson
      final zip = _zipOf(files);
      final imported = ScriptingPackageImporter.importFromArchiveBytes(
        zip,
        locale: const Locale('zh', 'CN'),
      );
      expect(imported.ok, isTrue);
      final gbL10n = imported.package!.scriptingMeta['_gbL10n'] as Map<String, dynamic>?;
      expect(gbL10n, isNotNull);
      expect(gbL10n!['resolvedLocale'], equals('zh-Hans'));
      expect((gbL10n['strings'] as Map)['save'], equals('保存'));
      expect(
        ScriptingPackageImporter.buildScriptJson(imported.package!).containsKey('_gbL10n'),
        isFalse,
      );
    });
  });

  group('3. Non-UTF-8 tolerant text decoding', () {
    test('tolerates Latin1, GBK, UTF-16LE/BE, and binary-in-txt resources without blocking import', () {
      // Latin1: "café,naïve\n"
      final latin1Csv = Uint8List.fromList([
        0x63, 0x61, 0x66, 0xE9, 0x2C, 0x6E, 0x61, 0xEF, 0x76, 0x65, 0x0A,
      ]);
      // GBK: "你好" (C4 E3 BA C3)
      final gbkTxt = Uint8List.fromList([0xC4, 0xE3, 0xBA, 0xC3]);
      // UTF-16LE BOM Localizable.strings
      final utf16LeStrings = _encodeUtf16LeWithBom('"hello" = "你好 UTF16LE";');
      // UTF-16BE BOM txt
      final utf16BeTxt = _encodeUtf16BeWithBom('UTF16BE OK');
      // Binary NUL bytes inside a .txt resource
      final binaryInTxt = Uint8List.fromList([0x89, 0x50, 0x00, 0x01, 0xFF]);

      final zip = _zipOf({
        'index.tsx': _minimalTsx,
        'data/menu.csv': latin1Csv,
        'data/gbk.txt': gbkTxt,
        'zh-Hans.lproj/Localizable.strings': utf16LeStrings,
        'data/utf16be.txt': utf16BeTxt,
        'data/raw_blob.txt': binaryInTxt,
      });

      final res = ScriptingPackageImporter.importFromArchiveBytes(
        zip,
        locale: const Locale('zh', 'CN'),
      );
      expect(res.ok, isTrue, reason: 'errors=${res.errors}');
      final pkg = res.package!;

      // Latin1 decoded cleanly
      expect(pkg.files['data/menu.csv'], equals('café,naïve\n'));
      // GBK did not fail import
      expect(pkg.files['data/gbk.txt'], isNotEmpty);
      // UTF-16LE Localizable.strings decoded & parsed into L10n bundle!
      expect(pkg.files['zh-Hans.lproj/Localizable.strings'], contains('你好 UTF16LE'));
      final l10n = ScriptingPackageImporter.extractL10nBundle(
        pkg.files,
        locale: const Locale('zh', 'CN'),
      );
      expect(l10n.strings['hello'], equals('你好 UTF16LE'));
      // UTF-16BE decoded cleanly
      expect(pkg.files['data/utf16be.txt'], equals('UTF16BE OK'));
      // Binary control bytes inside .txt preserved losslessly as base64 data URI
      expect(
        pkg.files['data/raw_blob.txt'],
        equals('data:application/octet-stream;base64,${base64Encode(binaryInTxt)}'),
      );
      // Non-blocking warnings recorded for all 5 non-UTF-8 files
      expect(res.warnings.length, greaterThanOrEqualTo(5));

      // Strict UTF-8 still enforced for executable code entry index.tsx
      final badCodeZip = _zipOf({'index.tsx': Uint8List.fromList([0xFF, 0xFE, 0x00])});
      expect(ScriptingPackageImporter.importFromArchiveBytes(badCodeZip).ok, isFalse);
    });
  });

  group('4. Module resolver: tsconfig paths, @/ alias, node_modules package.json, and resource modules', () {
    test('resolves tsconfig.json (with JSONC comments) paths & baseUrl, plus default @/ alias', () {
      const tsconfig = '''
{
  // JSONC line comment
  "compilerOptions": {
    /* block comment */
    "baseUrl": "./src",
    "paths": {
      "@/*": ["./*"],
      "@ui/*": ["./components/ui/*"],
      "@exact": ["./constants/theme.ts"],
    }
  }
}
''';
      final files = <String, String>{
        'tsconfig.json': tsconfig,
        'index.tsx': _minimalTsx,
        'src/utils/format.ts': 'export const fmt = (x: string) => x;',
        'src/components/ui/Button.tsx': 'export const Button = () => null;',
        'src/constants/theme.ts': 'export const PRIMARY = "#007AFF";',
        'src/services/api.ts': 'export const api = {};',
      };

      final r1 = resolveScriptingModuleDetail('@/utils/format', 'index.tsx', files);
      expect(r1?.path, equals('src/utils/format.ts'));
      expect(r1?.kind, equals(ScriptingModuleKind.code));
      expect(r1?.resolvedVia, equals('tsconfig_paths'));

      final r2 = resolveScriptingModuleDetail('@ui/Button', 'index.tsx', files);
      expect(r2?.path, equals('src/components/ui/Button.tsx'));
      expect(r2?.resolvedVia, equals('tsconfig_paths'));

      final r3 = resolveScriptingModuleDetail('@exact', 'index.tsx', files);
      expect(r3?.path, equals('src/constants/theme.ts'));
      expect(r3?.resolvedVia, equals('tsconfig_paths'));

      // baseUrl resolution (`services/api` -> `src/services/api.ts`)
      final r4 = resolveScriptingModuleDetail('services/api', 'index.tsx', files);
      expect(r4?.path, equals('src/services/api.ts'));
      expect(r4?.resolvedVia, equals('tsconfig_baseUrl'));

      // Default `@/` alias works even without tsconfig.json
      final filesNoTsconfig = Map<String, String>.from(files)..remove('tsconfig.json');
      final r5 = resolveScriptingModuleDetail('@/utils/format', 'index.tsx', filesNoTsconfig);
      expect(r5?.path, equals('src/utils/format.ts'));
      expect(r5?.resolvedVia, equals('at_alias'));
    });

    test('resolves package-local node_modules package.json (exports, module, main, scoped packages)', () {
      final files = <String, String>{
        'index.tsx': _minimalTsx,
        'node_modules/dayjs/package.json': jsonEncode({
          'name': 'dayjs',
          'main': 'dayjs.min.js',
          'module': 'esm/index.js',
        }),
        'node_modules/dayjs/dayjs.min.js': 'module.exports = {};',
        'node_modules/dayjs/esm/index.js': 'export default function dayjs() {}',
        'node_modules/@acme/kit/package.json': jsonEncode({
          'name': '@acme/kit',
          'exports': {
            '.': {'import': './dist/index.mjs', 'require': './dist/index.cjs'},
            './math': './dist/math.js',
            './*': './dist/*.js',
          },
        }),
        'node_modules/@acme/kit/dist/index.mjs': 'export const kit = 1;',
        'node_modules/@acme/kit/dist/index.cjs': 'module.exports = { kit: 1 };',
        'node_modules/@acme/kit/dist/math.js': 'export const add = (a, b) => a + b;',
        'node_modules/@acme/kit/dist/colors.js': 'export const red = "#f00";',
      };

      final dayjs = resolveScriptingModuleDetail('dayjs', 'index.tsx', files);
      expect(dayjs?.path, equals('node_modules/dayjs/esm/index.js'));
      expect(dayjs?.resolvedVia, equals('node_modules'));

      final acmeRoot = resolveScriptingModuleDetail('@acme/kit', 'index.tsx', files);
      expect(acmeRoot?.path, equals('node_modules/@acme/kit/dist/index.mjs'));
      expect(acmeRoot?.resolvedVia, equals('node_modules'));

      final acmeMath = resolveScriptingModuleDetail('@acme/kit/math', 'index.tsx', files);
      expect(acmeMath?.path, equals('node_modules/@acme/kit/dist/math.js'));

      final acmeWildcard = resolveScriptingModuleDetail('@acme/kit/colors', 'index.tsx', files);
      expect(acmeWildcard?.path, equals('node_modules/@acme/kit/dist/colors.js'));
    });

    test('resolves non-code resource modules (.json, .txt, .svg, .png, .jpg, .webp) with metadata & zero false dependency warnings', () {
      const indexCode = '''
import { Text } from "scripting";
import config from "./data/config.json";
import note from "./docs/readme.txt";
import icon from "@/assets/icon.svg";
import hero from "./assets/hero.png";
import photo from "./assets/photo.jpg";
import cover from "./assets/cover.webp";
import { kit } from "@acme/kit";
export default function App() {
  return <Text>{String(config.v) + note + icon + hero + photo + cover + kit}</Text>;
}
''';
      final files = <String, String>{
        'index.tsx': indexCode,
        'data/config.json': '{"v": 1}',
        'docs/readme.txt': 'hello',
        'src/assets/icon.svg': '<svg></svg>',
        'assets/hero.png': 'data:image/png;base64,iVBORw0KGgo=',
        'assets/photo.jpg': 'data:image/jpeg;base64,/9j/4AAQ',
        'assets/cover.webp': 'data:image/webp;base64,UklGRg==',
        'node_modules/@acme/kit/package.json': '{"main":"./index.js"}',
        'node_modules/@acme/kit/index.js': 'export const kit = 1;',
      };

      final jsonMod = resolveScriptingModuleDetail('./data/config.json', 'index.tsx', files);
      expect(jsonMod?.kind, equals(ScriptingModuleKind.json));
      expect(jsonMod?.mimeType, equals('application/json'));
      expect(jsonMod?.isAsset, isTrue);

      final txtMod = resolveScriptingModuleDetail('./docs/readme.txt', 'index.tsx', files);
      expect(txtMod?.kind, equals(ScriptingModuleKind.text));
      expect(txtMod?.mimeType, equals('text/plain'));

      final svgMod = resolveScriptingModuleDetail('@/assets/icon.svg', 'index.tsx', files);
      expect(svgMod?.path, equals('src/assets/icon.svg'));
      expect(svgMod?.kind, equals(ScriptingModuleKind.svg));
      expect(svgMod?.mimeType, equals('image/svg+xml'));

      final pngMod = resolveScriptingModuleDetail('./assets/hero.png', 'index.tsx', files);
      expect(pngMod?.kind, equals(ScriptingModuleKind.image));
      expect(pngMod?.mimeType, equals('image/png'));

      final jpgMod = resolveScriptingModuleDetail('./assets/photo.jpg', 'index.tsx', files);
      expect(jpgMod?.kind, equals(ScriptingModuleKind.image));
      expect(jpgMod?.mimeType, equals('image/jpeg'));

      final webpMod = resolveScriptingModuleDetail('./assets/cover.webp', 'index.tsx', files);
      expect(webpMod?.kind, equals(ScriptingModuleKind.image));
      expect(webpMod?.mimeType, equals('image/webp'));

      // Static dependency analysis emits ZERO warnings for all of the above!
      final ast = ScriptingParser.parse(indexCode);
      final issues = scriptingDependencyIssues(ast, 'index.tsx', files).toList();
      expect(issues, isEmpty);
    });

    test('rejects path-traversal in tsconfig paths and package.json exports', () {
      final files = <String, String>{
        'tsconfig.json': jsonEncode({
          'compilerOptions': {
            'paths': {
              '@evil/*': ['../../outside/*'],
            },
          },
        }),
        'node_modules/badpkg/package.json': jsonEncode({
          'exports': {'./escape': '../../../secret.ts'},
        }),
        'secret.ts': 'export const s = 1;',
      };

      expect(resolveScriptingModule('@evil/secret', 'index.tsx', files), isNull);
      expect(resolveScriptingModule('badpkg/escape', 'index.tsx', files), isNull);
      expect(resolveScriptingModule('../../secret', 'a/index.tsx', files), isNull);
    });
  });

  group('5. Binary asset materialization to sandbox directory & lossless ZIP round-trip', () {
    final samplePng = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
    );
    final sampleMp3 = Uint8List.fromList([0x49, 0x44, 0x33, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01]);

    test('materializes binary/SVG assets into sandbox Script.directory, blocks traversal, and preserves lossless ZIP round-trip', () async {
      final sandbox = MiniAppFileSandbox('parity-assets-test-${DateTime.now().microsecondsSinceEpoch}');
      addTearDown(() async {
        await sandbox.purgeSandbox();
      });

      final zip = _zipOf({
        'MediaApp/script.json': jsonEncode({
          'id': 'media-app',
          'name': 'MediaApp',
          'color': '#FF2D55',
        }),
        'MediaApp/index.tsx': _minimalTsx,
        'MediaApp/assets/logo.png': samplePng,
        'MediaApp/assets/chime.mp3': sampleMp3,
        'MediaApp/assets/badge.svg': '<svg viewBox="0 0 10 10"></svg>',
      });

      final imported = ScriptingPackageImporter.importFromArchiveBytes(zip);
      expect(imported.ok, isTrue);
      final cleanPkg = imported.package!;

      // Inject malicious traversal paths on a copy to verify materializer blocks them fail-closed
      final tamperedPkg = cleanPkg.copyWith(
        files: <String, String>{
          ...cleanPkg.files,
          '../escape.png': 'data:image/png;base64,${base64Encode(samplePng)}',
          'assets/../../outside.bin': 'data:application/octet-stream;base64,AAAA',
          '/absolute/evil.png': 'data:image/png;base64,AAAA',
          r'win\backslash.png': 'data:image/png;base64,AAAA',
          'C:/drive.png': 'data:image/png;base64,AAAA',
          'null\x00byte.png': 'data:image/png;base64,AAAA',
        },
      );

      final result = await ScriptingPackageImporter.materializePackageAssetsToDirectory(
        tamperedPkg,
        sandbox: sandbox,
      );

      expect(result.rootDirectory, equals(sandbox.rootPath));
      expect(result.writtenPaths.keys, containsAll(['assets/logo.png', 'assets/chime.mp3', 'assets/badge.svg']));
      // Code & manifest files are NOT written when includeTextFiles is false
      expect(result.writtenPaths.containsKey('index.tsx'), isFalse);
      expect(result.writtenPaths.containsKey('script.json'), isFalse);

      // All 6 traversal / unsafe paths were rejected!
      expect(result.rejectedPaths.length, equals(6));
      expect(result.rejectedPaths.containsKey('../escape.png'), isTrue);
      expect(result.rejectedPaths.containsKey('assets/../../outside.bin'), isTrue);
      expect(result.rejectedPaths.containsKey('/absolute/evil.png'), isTrue);
      expect(result.rejectedPaths.containsKey(r'win\backslash.png'), isTrue);
      expect(result.rejectedPaths.containsKey('C:/drive.png'), isTrue);
      expect(result.rejectedPaths.containsKey('null\x00byte.png'), isTrue);

      // Verify exact raw binary bytes materialized on disk inside sandbox
      expect(sandbox.readAsBytesSync(result.writtenPaths['assets/logo.png']!), equals(samplePng));
      expect(sandbox.readAsBytesSync(result.writtenPaths['assets/chime.mp3']!), equals(sampleMp3));
      expect(
        sandbox.readAsStringSync(result.writtenPaths['assets/badge.svg']!),
        equals('<svg viewBox="0 0 10 10"></svg>'),
      );

      // Verify lossless ZIP round-trip on cleanPkg after materialization
      final reExported = ScriptingPackageImporter.exportAsScriptingZipBytes(cleanPkg);
      final extractedPng = extractArchiveEntryBytes(
        reExported,
        '${cleanPkg.id}/assets/logo.png',
        filename: 'roundtrip.scripting',
      );
      final extractedMp3 = extractArchiveEntryBytes(
        reExported,
        '${cleanPkg.id}/assets/chime.mp3',
        filename: 'roundtrip.scripting',
      );
      expect(extractedPng, equals(samplePng));
      expect(extractedMp3, equals(sampleMp3));
    });

    test('resolveSafeAssetTargetPath rejects traversal and enforces root containment', () {
      expect(
        ScriptingPackageImporter.resolveSafeAssetTargetPath('/sandbox/app', 'assets/logo.png'),
        equals('/sandbox/app/assets/logo.png'),
      );
      expect(
        ScriptingPackageImporter.resolveSafeAssetTargetPath('/sandbox/app/', '../secret.png'),
        isNull,
      );
      expect(
        ScriptingPackageImporter.resolveSafeAssetTargetPath('/sandbox/app', 'a/../../b.png'),
        isNull,
      );
      expect(
        ScriptingPackageImporter.resolveSafeAssetTargetPath('/sandbox/app', '/etc/passwd'),
        isNull,
      );
      expect(
        ScriptingPackageImporter.resolveSafeAssetTargetPath('', 'assets/logo.png'),
        isNull,
      );
    });
  });
}
