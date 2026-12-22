import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/ui/chat/chat_empty_state.dart';

/// Minimal self-contained OpenType/TrueType binary inspector for bundled font tests.
class _ParsedSfntFont {
  const _ParsedSfntFont({
    required this.sfntVersion,
    required this.tables,
    required this.weightClass,
    required this.codePointToGlyphId,
  });

  final int sfntVersion;
  final Set<String> tables;
  final int? weightClass;
  final Map<int, int> codePointToGlyphId;

  static _ParsedSfntFont parse(Uint8List bytes) {
    if (bytes.length < 12) {
      throw const FormatException('Font file shorter than 12-byte SFNT header');
    }
    final bd = ByteData.sublistView(bytes);
    final sfntVersion = bd.getUint32(0, Endian.big);
    final numTables = bd.getUint16(4, Endian.big);
    if (bytes.length < 12 + numTables * 16) {
      throw const FormatException('Truncated SFNT table directory');
    }

    final tableRecords = <String, ({int offset, int length})>{};
    for (var i = 0; i < numTables; i++) {
      final rec = 12 + i * 16;
      final tag = String.fromCharCodes(bytes.sublist(rec, rec + 4));
      final offset = bd.getUint32(rec + 8, Endian.big);
      final length = bd.getUint32(rec + 12, Endian.big);
      if (offset + length > bytes.length) {
        throw FormatException('Table "$tag" extends past end of file');
      }
      tableRecords[tag] = (offset: offset, length: length);
    }

    int? weightClass;
    final os2 = tableRecords['OS/2'];
    if (os2 != null && os2.length >= 6) {
      weightClass = bd.getUint16(os2.offset + 4, Endian.big);
    }

    final cmapRec = tableRecords['cmap'];
    if (cmapRec == null) {
      throw const FormatException('Missing required OpenType cmap table');
    }
    final codePointToGlyphId = _parseUnicodeCmap(bytes, bd, cmapRec.offset, cmapRec.length);

    return _ParsedSfntFont(
      sfntVersion: sfntVersion,
      tables: tableRecords.keys.toSet(),
      weightClass: weightClass,
      codePointToGlyphId: codePointToGlyphId,
    );
  }

  static Map<int, int> _parseUnicodeCmap(
    Uint8List bytes,
    ByteData bd,
    int cmapOffset,
    int cmapLength,
  ) {
    if (cmapLength < 4) {
      throw const FormatException('Truncated cmap header');
    }
    final numSubtables = bd.getUint16(cmapOffset + 2, Endian.big);
    if (cmapLength < 4 + numSubtables * 8) {
      throw const FormatException('Truncated cmap encoding records');
    }

    int? format12Offset;
    int? format4Offset;

    for (var i = 0; i < numSubtables; i++) {
      final rec = cmapOffset + 4 + i * 8;
      final platformId = bd.getUint16(rec, Endian.big);
      final encodingId = bd.getUint16(rec + 2, Endian.big);
      final subOffset = cmapOffset + bd.getUint32(rec + 4, Endian.big);
      if (subOffset + 2 > bytes.length) continue;

      final isUnicode =
          platformId == 0 || (platformId == 3 && (encodingId == 1 || encodingId == 10));
      if (!isUnicode) continue;

      final format = bd.getUint16(subOffset, Endian.big);
      if (format == 12) {
        format12Offset ??= subOffset;
      } else if (format == 4) {
        format4Offset ??= subOffset;
      }
    }

    final mapping = <int, int>{};
    if (format4Offset != null) {
      _readFormat4(bd, format4Offset, mapping);
    }
    if (format12Offset != null) {
      _readFormat12(bd, format12Offset, mapping);
    }
    if (mapping.isEmpty) {
      throw const FormatException(
        'No Unicode Format 4 or Format 12 cmap subtable found',
      );
    }
    return mapping;
  }

  static void _readFormat4(ByteData bd, int offset, Map<int, int> out) {
    final segCountX2 = bd.getUint16(offset + 6, Endian.big);
    final segCount = segCountX2 ~/ 2;
    final endCodeBase = offset + 14;
    final startCodeBase = endCodeBase + segCountX2 + 2; // +2 reservedPad
    final idDeltaBase = startCodeBase + segCountX2;
    final idRangeOffsetBase = idDeltaBase + segCountX2;

    for (var i = 0; i < segCount; i++) {
      final endCode = bd.getUint16(endCodeBase + i * 2, Endian.big);
      final startCode = bd.getUint16(startCodeBase + i * 2, Endian.big);
      if (startCode == 0xFFFF && endCode == 0xFFFF) break;
      final idDelta = bd.getInt16(idDeltaBase + i * 2, Endian.big);
      final idRangeOffsetPos = idRangeOffsetBase + i * 2;
      final idRangeOffset = bd.getUint16(idRangeOffsetPos, Endian.big);

      for (var cp = startCode; cp <= endCode; cp++) {
        int glyphId;
        if (idRangeOffset == 0) {
          glyphId = (cp + idDelta) & 0xFFFF;
        } else {
          final glyphIdxPos = idRangeOffsetPos + idRangeOffset + (cp - startCode) * 2;
          final rawGlyphId = bd.getUint16(glyphIdxPos, Endian.big);
          glyphId = rawGlyphId == 0 ? 0 : (rawGlyphId + idDelta) & 0xFFFF;
        }
        if (glyphId != 0) {
          out[cp] = glyphId;
        }
      }
    }
  }

  static void _readFormat12(ByteData bd, int offset, Map<int, int> out) {
    final numGroups = bd.getUint32(offset + 12, Endian.big);
    for (var i = 0; i < numGroups; i++) {
      final grp = offset + 16 + i * 12;
      final startCharCode = bd.getUint32(grp, Endian.big);
      final endCharCode = bd.getUint32(grp + 4, Endian.big);
      final startGlyphId = bd.getUint32(grp + 8, Endian.big);
      for (var cp = startCharCode; cp <= endCharCode; cp++) {
        final glyphId = startGlyphId + (cp - startCharCode);
        if (glyphId != 0) {
          out[cp] = glyphId;
        }
      }
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Bundled Editorial Serif Font (Android/Cross-Platform Songti Guard)', () {
    test(
      'pubspec.yaml registers GrassBagEditorialSerif and ships a lightweight static SIL OFL 1.1 TTF',
      () {
        final pubspec = File('pubspec.yaml').readAsStringSync();
        expect(pubspec, contains('family: ${ChatEmptyState.editorialSerifFontFamily}'));
        expect(pubspec, contains('asset: ${ChatEmptyState.editorialSerifAssetPath}'));
        expect(pubspec, contains('weight: 400'));

        final fontFile = File(ChatEmptyState.editorialSerifAssetPath);
        expect(
          fontFile.existsSync(),
          isTrue,
          reason: 'Bundled editorial serif asset must exist in repository',
        );
        final bytes = fontFile.readAsBytesSync();
        // Guard against accidentally committing a multi-MB full CJK font into APK/IPA
        expect(bytes.length, greaterThan(8 * 1024));
        expect(
          bytes.length,
          lessThan(128 * 1024),
          reason: 'Editorial serif asset must stay a compact subset (< 128 KiB)',
        );

        final parsed = _ParsedSfntFont.parse(bytes);
        // TrueType outlines (0x00010000), static Regular (w400), zero variable-font fvar table
        expect(parsed.sfntVersion, 0x00010000);
        expect(parsed.weightClass, 400);
        expect(parsed.tables, isNot(contains('fvar')));
        expect(parsed.tables, containsAll(<String>['cmap', 'glyf', 'head', 'hhea', 'hmtx', 'OS/2']));

        final licenseFile = File('assets/fonts/OFL.txt');
        expect(licenseFile.existsSync(), isTrue);
        expect(
          licenseFile.readAsStringSync(),
          contains('SIL OPEN FONT LICENSE Version 1.1'),
        );
      },
    );

    test(
      'OpenType cmap covers 100% of every Unicode code point in ChatEmptyState editorial headlines and punctuation',
      () {
        final fontBytes = File(ChatEmptyState.editorialSerifAssetPath).readAsBytesSync();
        final parsed = _ParsedSfntFont.parse(fontBytes);
        final cmap = parsed.codePointToGlyphId;

        // 1. Every single editorial headline variant declared on ChatEmptyState
        expect(ChatEmptyState.editorialHeadlineVariants, isNotEmpty);
        expect(
          ChatEmptyState.editorialHeadlineVariants,
          containsAll(<String>[
            '静候此刻，想从哪里开始？',
            '片刻私语，阅后无痕',
          ]),
        );

        final missing = <String>[];
        for (final headline in ChatEmptyState.editorialHeadlineVariants) {
          for (final rune in headline.runes) {
            final glyphId = cmap[rune];
            if (glyphId == null || glyphId == 0) {
              missing.add(
                '"${String.fromCharCode(rune)}" (U+${rune.toRadixString(16).toUpperCase().padLeft(4, '0')}) in "$headline"',
              );
            }
          }
        }
        expect(
          missing,
          isEmpty,
          reason:
              'Bundled editorial serif TTF is missing glyphs required by ChatEmptyState headlines! '
              'Re-subset ${ChatEmptyState.editorialSerifAssetPath} to include: ${missing.join(', ')}',
        );

        // 2. Explicit spot-check on historically mis-rendered Simplified glyphs & fullwidth punctuation
        for (final ch in const ['静', '候', '此', '刻', '，', '想', '从', '哪', '里', '开', '始', '？', '片', '私', '语', '阅', '后', '无', '痕']) {
          final cp = ch.runes.single;
          expect(
            cmap[cp],
            isNotNull,
            reason: 'Expected non-zero cmap glyph for "$ch"',
          );
          expect(cmap[cp], greaterThan(0));
        }

        // 3. Common Chinese punctuation and printable ASCII safety net
        const requiredPunctuation = '，。、？！；：…—·「」『』（）《》“”‘’～';
        for (final rune in requiredPunctuation.runes) {
          expect(
            cmap[rune],
            greaterThan(0),
            reason: 'Missing common Chinese punctuation U+${rune.toRadixString(16).toUpperCase()}',
          );
        }
        for (var cp = 0x20; cp <= 0x7E; cp++) {
          expect(
            cmap[cp],
            greaterThan(0),
            reason: 'Missing printable ASCII U+${cp.toRadixString(16).toUpperCase()}',
          );
        }
      },
    );

    test(
      'subsetted GrassBagEditorialSerif is strictly reserved for static ChatEmptyState headlines (never dynamic user copy)',
      () {
        final emptyStateSrc =
            File('lib/ui/chat/chat_empty_state.dart').readAsStringSync();
        // Verify source file routes headlineLabel strictly through static constants
        expect(
          emptyStateSrc,
          contains('state.isTemporaryChat\n        ? temporaryEditorialHeadline\n        : normalEditorialHeadline'),
        );

        // Scan all app/lib Dart files to ensure the subset font family is never
        // applied outside ChatEmptyState's static editorial headline.
        final libDir = Directory('lib');
        final offendingFiles = <String>[];
        for (final entity in libDir.listSync(recursive: true)) {
          if (entity is! File || !entity.path.endsWith('.dart')) continue;
          final normalized = entity.path.replaceAll('\\', '/');
          if (normalized.endsWith('lib/ui/chat/chat_empty_state.dart')) {
            continue;
          }
          final content = entity.readAsStringSync();
          if (content.contains(ChatEmptyState.editorialSerifFontFamily)) {
            offendingFiles.add(normalized);
          }
        }
        expect(
          offendingFiles,
          isEmpty,
          reason:
              'Subsetted font ${ChatEmptyState.editorialSerifFontFamily} must only be used on '
              'static ChatEmptyState headlines to avoid mixed serif/sans fallback on unknown characters',
        );
      },
    );

    testWidgets(
      'Flutter rootBundle & FontLoader load the bundled GrassBagEditorialSerif asset cleanly',
      (tester) async {
        await tester.runAsync(() async {
          final byteData =
              await rootBundle.load(ChatEmptyState.editorialSerifAssetPath);
          expect(byteData.lengthInBytes, greaterThan(8 * 1024));

          final loader = FontLoader(ChatEmptyState.editorialSerifFontFamily)
            ..addFont(Future<ByteData>.value(byteData));
          await loader.load();
        });
      },
    );
  });
}
