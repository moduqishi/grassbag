import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/services/native_bridge.dart';
import 'package:grassbag/ui/common/archive_preview_utils.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _kNativeChannel = MethodChannel('dev.grassbag/native');

String _encodeJsonForIsolateTest(Map<String, dynamic> value) => jsonEncode(value);

// ── Deterministic TAR / PAX / ZIP fixture builders ───────────────────────────

Uint8List _buildPaxRecordBytes(String key, String value) {
  final body = utf8.encode(' $key=$value\n');
  // POSIX.1-2001 PAX: length includes the decimal length digits themselves.
  var totalLen = body.length + 1;
  while (true) {
    final digits = totalLen.toString().length;
    final candidate = digits + body.length;
    if (candidate == totalLen) break;
    totalLen = candidate;
  }
  final out = BytesBuilder()
    ..add(ascii.encode(totalLen.toString()))
    ..add(body);
  return out.toBytes();
}

Uint8List _buildTarHeader({
  required String name,
  required int typeFlag,
  int size = 0,
  Uint8List? rawSizeField,
  int mtime = 1700000000,
}) {
  final hdr = Uint8List(512);
  final nameBytes = utf8.encode(name);
  hdr.setRange(0, nameBytes.length.clamp(0, 100), nameBytes);
  hdr.setRange(100, 108, ascii.encode('0000644\x00'));
  hdr.setRange(108, 116, ascii.encode('0000000\x00'));
  hdr.setRange(116, 124, ascii.encode('0000000\x00'));
  if (rawSizeField != null) {
    hdr.setRange(124, 124 + rawSizeField.length.clamp(0, 12), rawSizeField);
  } else {
    final sizeOct = size.toRadixString(8).padLeft(11, '0');
    hdr.setRange(124, 136, ascii.encode('$sizeOct\x00'));
  }
  final mtimeOct = mtime.toRadixString(8).padLeft(11, '0');
  hdr.setRange(136, 148, ascii.encode('$mtimeOct\x00'));
  for (var i = 148; i < 156; i++) {
    hdr[i] = 0x20;
  }
  hdr[156] = typeFlag;
  hdr.setRange(257, 263, ascii.encode('ustar\x00'));
  hdr.setRange(263, 265, ascii.encode('00'));
  var sum = 0;
  for (final b in hdr) {
    sum += b;
  }
  hdr.setRange(148, 156, ascii.encode('${sum.toRadixString(8).padLeft(6, '0')}\x00 '));
  return hdr;
}

void _appendTarPaddedData(BytesBuilder out, Uint8List data) {
  if (data.isEmpty) return;
  out.add(data);
  final rem = data.length % 512;
  if (rem != 0) {
    out.add(Uint8List(512 - rem));
  }
}

Uint8List _buildPaxTarEntry({
  required String shortHeaderName,
  required Map<String, String> paxRecords,
  required Uint8List payload,
  int? overrideHeaderSize,
}) {
  final out = BytesBuilder();
  final paxBuilder = BytesBuilder();
  for (final entry in paxRecords.entries) {
    paxBuilder.add(_buildPaxRecordBytes(entry.key, entry.value));
  }
  final paxBytes = paxBuilder.toBytes();
  out.add(_buildTarHeader(
    name: 'PaxHeader/$shortHeaderName',
    typeFlag: 0x78, // 'x' PAX extended header
    size: paxBytes.length,
  ));
  _appendTarPaddedData(out, paxBytes);

  out.add(_buildTarHeader(
    name: shortHeaderName,
    typeFlag: 0x30, // '0' regular file
    size: overrideHeaderSize ?? payload.length,
  ));
  _appendTarPaddedData(out, payload);
  return out.toBytes();
}

int _crc32(List<int> bytes) {
  var c = 0xFFFFFFFF;
  for (final b in bytes) {
    c ^= b;
    for (var k = 0; k < 8; k++) {
      c = ((c & 1) != 0) ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1);
    }
  }
  return (c ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}

void _writeU16LE(ByteData bd, int off, int val) => bd.setUint16(off, val & 0xFFFF, Endian.little);
void _writeU32LE(ByteData bd, int off, int val) =>
    bd.setUint32(off, val & 0xFFFFFFFF, Endian.little);

Uint8List _buildZipFixture(List<({String name, String text, bool deflate})> entries) {
  final localOut = BytesBuilder();
  final centralOut = BytesBuilder();
  var offset = 0;

  for (final e in entries) {
    final nameBytes = utf8.encode(e.name);
    final raw = utf8.encode(e.text);
    final method = e.deflate ? 8 : 0;
    final comp = e.deflate ? ZLibEncoder(raw: true).convert(raw) : raw;
    final crc = _crc32(raw);

    final local = Uint8List(30);
    final lbd = ByteData.sublistView(local);
    _writeU32LE(lbd, 0, 0x04034B50);
    _writeU16LE(lbd, 4, 20);
    _writeU16LE(lbd, 6, 0x0800);
    _writeU16LE(lbd, 8, method);
    _writeU32LE(lbd, 14, crc);
    _writeU32LE(lbd, 18, comp.length);
    _writeU32LE(lbd, 22, raw.length);
    _writeU16LE(lbd, 26, nameBytes.length);
    localOut.add(local);
    localOut.add(nameBytes);
    localOut.add(comp);

    final central = Uint8List(46);
    final cbd = ByteData.sublistView(central);
    _writeU32LE(cbd, 0, 0x02014B50);
    _writeU16LE(cbd, 4, 20);
    _writeU16LE(cbd, 6, 20);
    _writeU16LE(cbd, 8, 0x0800);
    _writeU16LE(cbd, 10, method);
    _writeU32LE(cbd, 16, crc);
    _writeU32LE(cbd, 20, comp.length);
    _writeU32LE(cbd, 24, raw.length);
    _writeU16LE(cbd, 28, nameBytes.length);
    _writeU32LE(cbd, 42, offset);
    centralOut.add(central);
    centralOut.add(nameBytes);

    offset += local.length + nameBytes.length + comp.length;
  }

  final centralBytes = centralOut.toBytes();
  final eocd = Uint8List(22);
  final ebd = ByteData.sublistView(eocd);
  _writeU32LE(ebd, 0, 0x06054B50);
  _writeU16LE(ebd, 8, entries.length);
  _writeU16LE(ebd, 10, entries.length);
  _writeU32LE(ebd, 12, centralBytes.length);
  _writeU32LE(ebd, 16, offset);

  return (BytesBuilder()
        ..add(localOut.toBytes())
        ..add(centralBytes)
        ..add(eocd))
      .toBytes();
}

Uint8List _buildMalformedZip64WithOverflow({
  required List<int> rawUncomp64,
  required List<int> rawComp64,
  required List<int> rawLocalOff64,
}) {
  final nameBytes = utf8.encode('evil.bin');
  final payload = utf8.encode('hello');

  final local = Uint8List(30);
  final lbd = ByteData.sublistView(local);
  _writeU32LE(lbd, 0, 0x04034B50);
  _writeU16LE(lbd, 4, 45);
  _writeU16LE(lbd, 6, 0x0800);
  _writeU16LE(lbd, 8, 0);
  _writeU32LE(lbd, 14, _crc32(payload));
  _writeU32LE(lbd, 18, payload.length);
  _writeU32LE(lbd, 22, payload.length);
  _writeU16LE(lbd, 26, nameBytes.length);

  final extra = Uint8List(4 + 24);
  final exBd = ByteData.sublistView(extra);
  _writeU16LE(exBd, 0, 0x0001); // ZIP64 extra field
  _writeU16LE(exBd, 2, 24);
  extra.setRange(4, 12, rawUncomp64);
  extra.setRange(12, 20, rawComp64);
  extra.setRange(20, 28, rawLocalOff64);

  final cdOff = local.length + nameBytes.length + payload.length;
  final central = Uint8List(46);
  final cbd = ByteData.sublistView(central);
  _writeU32LE(cbd, 0, 0x02014B50);
  _writeU16LE(cbd, 4, 45);
  _writeU16LE(cbd, 6, 45);
  _writeU16LE(cbd, 8, 0x0800);
  _writeU16LE(cbd, 10, 0);
  _writeU32LE(cbd, 16, _crc32(payload));
  _writeU32LE(cbd, 20, 0xFFFFFFFF);
  _writeU32LE(cbd, 24, 0xFFFFFFFF);
  _writeU16LE(cbd, 28, nameBytes.length);
  _writeU16LE(cbd, 30, extra.length);
  _writeU32LE(cbd, 42, 0xFFFFFFFF);

  final cdSize = central.length + nameBytes.length + extra.length;
  final eocd = Uint8List(22);
  final ebd = ByteData.sublistView(eocd);
  _writeU32LE(ebd, 0, 0x06054B50);
  _writeU16LE(ebd, 8, 1);
  _writeU16LE(ebd, 10, 1);
  _writeU32LE(ebd, 12, cdSize);
  _writeU32LE(ebd, 16, cdOff);

  return (BytesBuilder()
        ..add(local)
        ..add(nameBytes)
        ..add(payload)
        ..add(central)
        ..add(nameBytes)
        ..add(extra)
        ..add(eocd))
      .toBytes();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('B-1 TAR/PAX UTF-8 byte-offset parsing & integer overflow / infinite-loop guards', () {
    test('TAR+PAX archive with >100 UTF-8 bytes Chinese + Emoji paths lists & extracts 100% intact',
        () {
      const longChineseEmojiPath =
          '文档中心/2026年春季产品架构评审_🚀🎉/子目录_中文路径字节偏移测试_🔥✨/超长中文与Emoji文件名回归验证用例_完整还原测试报告.md';
      const pathWithEquals = '配置目录/env=prod_🧪/参数=默认_🎯/config.yaml';

      expect(utf8.encode(longChineseEmojiPath).length, greaterThan(100));

      const content1 = '# 归档回归报告 🚀\n\nPOSIX PAX 按 UTF-8 字节长度切分验证通过！';
      const content2 = 'mode: prod\nemoji: "🎯"\n';

      final tarBuilder = BytesBuilder()
        ..add(_buildPaxTarEntry(
          shortHeaderName: 'truncated_1.md',
          paxRecords: {
            'mtime': '1700000123.456',
            'path': longChineseEmojiPath,
            'comment': '中文注释_✨',
          },
          payload: Uint8List.fromList(utf8.encode(content1)),
        ))
        ..add(_buildPaxTarEntry(
          shortHeaderName: 'truncated_2.yaml',
          paxRecords: {
            'path': pathWithEquals,
            'size': utf8.encode(content2).length.toString(),
          },
          payload: Uint8List.fromList(utf8.encode(content2)),
          overrideHeaderSize: 0,
        ))
        ..add(Uint8List(1024));

      final tarBytes = tarBuilder.toBytes();

      // Raw TAR listing + extraction
      final listing = parseArchiveBytes(tarBytes, filename: 'chinese_emoji.tar');
      expect(listing.format, 'tar');
      expect(listing.totalEntries, 2);
      expect(listing.entries.map((e) => e.path), containsAll([longChineseEmojiPath, pathWithEquals]));

      final extracted1 = extractArchiveEntryBytes(tarBytes, longChineseEmojiPath);
      expect(extracted1, isNotNull);
      expect(utf8.decode(extracted1!), content1);

      final extracted2 = extractArchiveEntryBytes(tarBytes, pathWithEquals);
      expect(extracted2, isNotNull);
      expect(utf8.decode(extracted2!), content2);

      // TAR.GZ round-trip
      final tgzBytes = Uint8List.fromList(gzip.encode(tarBytes));
      final tgzListing = parseArchiveBytes(tgzBytes, filename: 'chinese_emoji.tar.gz');
      expect(tgzListing.format, 'tar.gz');
      expect(
        tgzListing.entries.map((e) => e.path),
        containsAll([longChineseEmojiPath, pathWithEquals]),
      );
      expect(
        utf8.decode(extractArchiveEntryBytes(tgzBytes, longChineseEmojiPath)!),
        content1,
      );
    });

    test('malformed PAX record lengths (0 / negative / out-of-bounds / truncated) terminate cleanly',
        () {
      for (final rawPax in const [
        '0 path=bad.txt\n',
        '-12 path=bad.txt\n',
        '1 path=bad.txt\n',
        '999999 path=bad.txt\n',
        'nondigit path=bad.txt\n',
        '15 noequalsline\n',
      ]) {
        final paxBytes = Uint8List.fromList(utf8.encode(rawPax));
        final out = BytesBuilder()
          ..add(_buildTarHeader(name: 'PaxHeader/bad', typeFlag: 0x78, size: paxBytes.length));
        _appendTarPaddedData(out, paxBytes);
        final payload = Uint8List.fromList(utf8.encode('fallback'));
        out.add(_buildTarHeader(name: 'fallback.txt', typeFlag: 0x30, size: payload.length));
        _appendTarPaddedData(out, payload);
        out.add(Uint8List(1024));

        final tarBytes = out.toBytes();
        final sw = Stopwatch()..start();
        final listing = parseArchiveBytes(tarBytes, filename: 'malformed_pax.tar');
        final extracted = extractArchiveEntryBytes(tarBytes, 'fallback.txt');
        sw.stop();

        expect(sw.elapsedMilliseconds, lessThan(500));
        expect(listing.format, 'tar');
        expect(listing.entries.map((e) => e.path), ['fallback.txt']);
        expect(utf8.decode(extracted!), 'fallback');
      }
    });

    test('malformed TAR with negative PAX size (-512 / -1024) never throws RangeError or loops', () {
      for (final badSize in const ['-512', '-1024', '-4096', '99999999999999999999999']) {
        final tarBuilder = BytesBuilder()
          ..add(_buildPaxTarEntry(
            shortHeaderName: 'valid_before.txt',
            paxRecords: {'path': 'ok/valid_before.txt'},
            payload: Uint8List.fromList(utf8.encode('good')),
          ))
          ..add(_buildPaxTarEntry(
            shortHeaderName: 'poison.bin',
            paxRecords: {'path': 'poison/entry.bin', 'size': badSize},
            payload: Uint8List(0),
            overrideHeaderSize: 0,
          ))
          ..add(Uint8List(1024));

        final malformedTar = tarBuilder.toBytes();
        final sw = Stopwatch()..start();
        final listing = parseArchiveBytes(malformedTar, filename: 'bad_$badSize.tar');
        final extractedBad = extractArchiveEntryBytes(malformedTar, 'poison/entry.bin');
        final extractedGood = extractArchiveEntryBytes(malformedTar, 'ok/valid_before.txt');
        sw.stop();

        expect(sw.elapsedMilliseconds, lessThan(500));
        expect(listing.format, 'tar');
        expect(listing.entries.map((e) => e.path), ['ok/valid_before.txt']);
        expect(extractedBad, isNull);
        expect(utf8.decode(extractedGood!), 'good');
      }
    });

    test('malformed TAR with GNU base-256 negative/overflow headers & negative octal exits safely',
        () {
      final malformedHeaders = <Uint8List>[
        // GNU base-256 negative two's complement (-512): 0xFF ... 0xFE 0x00
        Uint8List.fromList([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE, 0x00]),
        // GNU base-256 negative two's complement (-1024): 0xFF ... 0xFC 0x00
        Uint8List.fromList([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFC, 0x00]),
        // GNU base-256 positive overflow > 64-bit (MSB=0x80, bit6=0, non-zero upper bytes)
        Uint8List.fromList([0x81, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]),
        // GNU base-256 positive overflow that previously wrapped to negative in 64-bit signed int
        Uint8List.fromList([0x80, 0x00, 0x00, 0x00, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0xFC, 0x00]),
        // Negative ASCII octal "-1000" (-512)
        Uint8List.fromList(ascii.encode('-1000\x00\x00\x00\x00\x00\x00\x00')),
      ];

      for (final rawSize in malformedHeaders) {
        final tar = (BytesBuilder()
              ..add(_buildTarHeader(
                name: 'overflow.bin',
                typeFlag: 0x30,
                rawSizeField: rawSize,
              ))
              ..add(Uint8List(1024)))
            .toBytes();

        final sw = Stopwatch()..start();
        final listing = parseArchiveBytes(tar, filename: 'overflow.tar');
        final extracted = extractArchiveEntryBytes(tar, 'overflow.bin');
        sw.stop();

        expect(sw.elapsedMilliseconds, lessThan(500));
        expect(listing.format, 'tar');
        expect(listing.entries, isEmpty);
        expect(extracted, isNull);
      }
    });

    test('malformed ZIP64 with signed-negative/overflowing 64-bit sizes returns safely without RangeError',
        () {
      // All-ones 0xFFFFFFFFFFFFFFFF (previously wrapped to -1 in Dart 64-bit int)
      final negOne = List<int>.filled(8, 0xFF);
      // 0x8000000000000000 (MSB set -> signed negative)
      final msbSet = [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x80];
      // 0x0020000000000000 (> 2^53 - 1)
      final aboveSafe = [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x20, 0x00];

      for (final bad64 in [negOne, msbSet, aboveSafe]) {
        final zip = _buildMalformedZip64WithOverflow(
          rawUncomp64: bad64,
          rawComp64: bad64,
          rawLocalOff64: bad64,
        );
        final listing = parseArchiveBytes(zip, filename: 'evil64.zip');
        expect(listing.format, 'zip');
        expect(listing.entries, isEmpty);
        expect(extractArchiveEntryBytes(zip, 'evil.bin'), isNull);
      }
    });
  });

  group('B-1 XML OOM indent cap & RTF / XLSX / PPTX performance and bounds', () {
    test('prettyFormatXml caps indent depth at 48 for 10,000 unclosed <a> tags and bounds total output',
        () {
      final deepXml = '<a>' * 10000;
      final sw = Stopwatch()..start();
      final formatted = prettyFormatXml(deepXml);
      sw.stop();

      expect(formatted, isNotNull);
      expect(sw.elapsedMilliseconds, lessThan(2000));
      // Uncapped would allocate ~100M spaces (~200 MB); capped at 48*2 spaces stays ~1 MB.
      expect(formatted!.length, lessThan(1200000));

      final lines = formatted.split('\n');
      expect(lines.length, 10000);
      var maxLeadingSpaces = 0;
      for (final line in lines) {
        final leading = line.length - line.trimLeft().length;
        if (leading > maxLeadingSpaces) maxLeadingSpaces = leading;
      }
      expect(maxLeadingSpaces, 48 * 2);

      // Extreme input right below 400KB limit (130,000 unclosed <a> tags): total output capped.
      final extremeXml = '<a>' * 130000;
      final extremeFormatted = prettyFormatXml(extremeXml);
      expect(extremeFormatted, isNotNull);
      expect(extremeFormatted!.length, lessThanOrEqualTo(2 * 1024 * 1024 + 256));
      expect(extremeFormatted, contains('已达安全上限'));

      // Normal XML formatting remains crisp and unindents cleanly after >48 depth.
      final nestedClose = '${'<a>' * 55}leaf${'</a>' * 55}';
      final closedFormatted = prettyFormatXml(nestedClose);
      expect(closedFormatted, isNotNull);
      final closedLines = closedFormatted!.split('\n');
      expect(closedLines.first, '<a>');
      expect(closedLines.last, '</a>');
    });

    test('extractRtfPlainText handles control words, Unicode escapes, skip groups, and large input fast',
        () {
      const sampleRtf =
          r'{\rtf1\ansi\deff0{\fonttbl{\f0 Arial;}}{\*\generator TestGen 1.0}'
          r'\uc1\u20320?\u22909?\~RTF\par '
          r'Line2\tab 100\% \{ok\} \\done}';
      final plain = extractRtfPlainText(sampleRtf);
      expect(plain, contains('你好 RTF'));
      expect(plain, contains('Line2\t100'));
      expect(plain, contains('{ok}'));
      expect(plain, contains(r'\done'));
      expect(plain, isNot(contains('Arial')));
      expect(plain, isNot(contains('TestGen')));

      // Large RTF stress test (20,000 control words) should complete rapidly with zero RegExp-in-loop churn.
      final bigRtf = StringBuffer(r'{\rtf1\ansi ');
      for (var i = 0; i < 10000; i++) {
        bigRtf.write(r'\b\fs24\cf-1 ');
        bigRtf.write('word$i');
        bigRtf.write(r'\b0\par ');
      }
      bigRtf.write('}');
      final sw = Stopwatch()..start();
      final bigPlain = extractRtfPlainText(bigRtf.toString());
      sw.stop();
      expect(sw.elapsedMilliseconds, lessThan(2000));
      expect(bigPlain, contains('word0'));
      expect(bigPlain, contains('word9999'));
    });

    test('extractXlsxSheets reuses single ZIP CD parse and caps at 32 sheets by default', () {
      final zipEntries = <({String name, String text, bool deflate})>[];
      final wbSheets = StringBuffer();
      final rels = StringBuffer();
      for (var i = 1; i <= 40; i++) {
        wbSheets.write('<sheet name="工作表_$i" r:id="rId$i"/>');
        rels.write('<Relationship Id="rId$i" Target="worksheets/sheet$i.xml"/>');
        zipEntries.add((
          name: 'xl/worksheets/sheet$i.xml',
          text: '<worksheet><sheetData>'
              '<row r="1"><c r="A1" t="s"><v>0</v></c><c r="C1"><v>${i * 10}</v></c></row>'
              '</sheetData></worksheet>',
          deflate: true,
        ));
      }
      zipEntries.add((
        name: 'xl/workbook.xml',
        text: '<workbook><sheets>$wbSheets</sheets></workbook>',
        deflate: true,
      ));
      zipEntries.add((
        name: 'xl/_rels/workbook.xml.rels',
        text: '<Relationships>$rels</Relationships>',
        deflate: true,
      ));
      zipEntries.add((
        name: 'xl/sharedStrings.xml',
        text: '<sst><si><t>指标</t></si></sst>',
        deflate: true,
      ));

      final xlsxBytes = _buildZipFixture(zipEntries);
      final sheets = extractXlsxSheets(xlsxBytes);
      expect(sheets.length, 32);
      expect(sheets.first.name, '工作表_1');
      expect(sheets.first.rows.first, ['指标', '', '10']);
      expect(sheets.last.name, '工作表_32');
      expect(sheets.last.rows.first, ['指标', '', '320']);

      final capped = extractXlsxSheets(xlsxBytes, maxSheets: 5);
      expect(capped.length, 5);
    });

    test('extractPptxSlides sorts numerically, reuses single ZIP CD parse, and caps at 120 slides', () {
      final zipEntries = <({String name, String text, bool deflate})>[];
      // Insert in reverse order to verify sorting happens before capping at 120.
      for (var i = 135; i >= 1; i--) {
        zipEntries.add((
          name: 'ppt/slides/slide$i.xml',
          text: '<p:sld><p:cSld><p:spTree>'
              '<p:sp><p:nvSpPr><p:nvPr><p:ph type="title"/></p:nvPr></p:nvSpPr>'
              '<p:txBody><a:p><a:r><a:t>第 $i 页标题</a:t></a:r></a:p></p:txBody></p:sp>'
              '<p:sp><p:txBody><a:p><a:r><a:t>要点 $i</a:t></a:r></a:p></p:txBody></p:sp>'
              '</p:spTree></p:cSld></p:sld>',
          deflate: true,
        ));
      }

      final pptxBytes = _buildZipFixture(zipEntries);
      final slides = extractPptxSlides(pptxBytes);
      expect(slides.length, 120);
      expect(slides.first.index, 1);
      expect(slides.first.title, '第 1 页标题');
      expect(slides.first.lines, ['要点 1']);
      expect(slides.last.index, 120);
      expect(slides.last.title, '第 120 页标题');
      expect(slides.last.lines, ['要点 120']);

      final capped = extractPptxSlides(pptxBytes, maxSlides: 8);
      expect(capped.length, 8);
      expect(capped.last.index, 8);
    });
  });

  group('B-2 GrassBagStorage deep-copy isolation & native write failure SharedPreferences guard', () {
    setUp(() {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      GrassBagStorage.instance.resetCacheForTest();
      GrassBagNativeBridge.instance.setPluginVerifiedForTest(false);
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_kNativeChannel, null);
      debugDefaultTargetPlatformOverride = null;
      GrassBagNativeBridge.instance.setPluginVerifiedForTest(false);
      GrassBagStorage.instance.resetCacheForTest();
    });

    test(
        'saveOfflineHistory and saveStartupSnapshot deep-copy nested Map/List before enqueue so immediate caller mutations cause zero race or tearing',
        () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      GrassBagNativeBridge.instance.setPluginVerifiedForTest(true);

      final blockFirstHistory = Completer<void>();
      final blockFirstSnapshot = Completer<void>();
      final historyWrites = <String>[];
      final snapshotWrites = <String>[];

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_kNativeChannel, (call) async {
        if (call.method == 'storage.writeJson') {
          final args = Map<Object?, Object?>.from(call.arguments as Map);
          final name = args['name']?.toString() ?? '';
          final data = args['data']?.toString() ?? '';
          if (name == 'offline_history_v1.json') {
            if (historyWrites.isEmpty) {
              historyWrites.add(data);
              await blockFirstHistory.future;
              return true;
            }
            historyWrites.add(data);
            return true;
          }
          if (name == 'startup_snapshot_v1.json') {
            if (snapshotWrites.isEmpty) {
              snapshotWrites.add(data);
              await blockFirstSnapshot.future;
              return true;
            }
            snapshotWrites.add(data);
            return true;
          }
        }
        return null;
      });

      // 1) Offline history: block queue with write #1, enqueue write #2, then mutate nested Map/List immediately.
      final h1Future = GrassBagStorage.instance.saveOfflineHistory({
        'local': {'rev': 1},
      });
      final nestedTurns = <Map<String, dynamic>>[
        {
          'turnId': 't1',
          'parts': <String>['alpha', 'beta'],
        },
      ];
      final nestedSession = <String, dynamic>{
        'title': '初始会话标题',
        'turns': nestedTurns,
      };
      final mutableHistory = <String, dynamic>{
        'local': <String, dynamic>{
          'sessions': <String, dynamic>{'s1': nestedSession},
        },
      };

      final h2Future = GrassBagStorage.instance.saveOfflineHistory(mutableHistory);

      // Mutate every nested container immediately while h2Future is still waiting in the write queue!
      (nestedTurns.first['parts'] as List<String>).add('MUTATED_AFTER_ENQUEUE');
      nestedTurns.add({'turnId': 't2_mutated'});
      nestedSession['title'] = '已被篡改';
      (mutableHistory['local'] as Map<String, dynamic>)['sessions'] = <String, dynamic>{};
      mutableHistory.clear();

      blockFirstHistory.complete();
      await Future.wait([h1Future, h2Future]);

      expect(historyWrites.length, 2);
      final persistedHistory = jsonDecode(historyWrites[1]) as Map<String, dynamic>;
      final persistedSession =
          ((persistedHistory['local'] as Map)['sessions'] as Map)['s1'] as Map<String, dynamic>;
      expect(persistedSession['title'], '初始会话标题');
      expect((persistedSession['turns'] as List).length, 1);
      expect(((persistedSession['turns'] as List).first as Map)['parts'], ['alpha', 'beta']);

      // 2) Startup snapshot: block queue with write #1, enqueue write #2, then mutate nested structures immediately.
      final s1Future = GrassBagStorage.instance.saveStartupSnapshot({
        'local': {'rev': 1},
      });
      final nestedSessionsList = <Map<String, dynamic>>[
        {
          'id': 'snap-1',
          'tags': <String>['pinned'],
        },
      ];
      final mutableSnapshot = <String, dynamic>{
        'local': <String, dynamic>{
          'activeModelId': 'deepseek-chat',
          'sessions': nestedSessionsList,
        },
      };

      final s2Future = GrassBagStorage.instance.saveStartupSnapshot(mutableSnapshot);

      (nestedSessionsList.first['tags'] as List<String>).add('CORRUPTED');
      nestedSessionsList.clear();
      (mutableSnapshot['local'] as Map<String, dynamic>)['activeModelId'] = 'corrupted-model';
      mutableSnapshot.clear();

      blockFirstSnapshot.complete();
      await Future.wait([s1Future, s2Future]);

      expect(snapshotWrites.length, 2);
      final persistedSnapshot = jsonDecode(snapshotWrites[1]) as Map<String, dynamic>;
      final persistedLocal = persistedSnapshot['local'] as Map<String, dynamic>;
      expect(persistedLocal['activeModelId'], 'deepseek-chat');
      expect((persistedLocal['sessions'] as List).length, 1);
      expect(((persistedLocal['sessions'] as List).first as Map)['tags'], ['pinned']);

      // Verify unmodifiable nested Map/List snapshots are transferable across real Dart isolates (compute).
      final immutableTree = Map<String, dynamic>.unmodifiable(<String, dynamic>{
        'nested': Map<String, dynamic>.unmodifiable(<String, dynamic>{
          'items': List<dynamic>.unmodifiable(<Object?>['a', 1, true]),
        }),
      });
      final isolateEncoded = await compute(_encodeJsonForIsolateTest, immutableTree);
      expect(jsonDecode(isolateEncoded), {
        'nested': {
          'items': ['a', 1, true],
        },
      });
    });

    test(
        'verified native runtime never falls back to SharedPreferences when writeCacheJson fails (false or PlatformException)',
        () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      GrassBagNativeBridge.instance.setPluginVerifiedForTest(true);

      var mode = 'false';
      var writeAttempts = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_kNativeChannel, (call) async {
        if (call.method == 'storage.writeJson') {
          writeAttempts++;
          if (mode == 'false') return false;
          throw PlatformException(code: 'ENOSPC', message: 'No space left on device');
        }
        return null;
      });

      await GrassBagStorage.instance.saveOfflineHistory({
        'local': {'large': 'x' * 4096},
      });
      await GrassBagStorage.instance.saveStartupSnapshot({
        'local': {'activeModelId': 'deepseek-chat'},
      });

      mode = 'throw';
      await GrassBagStorage.instance.saveOfflineHistory({
        'local': {'large': 'y' * 4096},
      });
      await GrassBagStorage.instance.saveStartupSnapshot({
        'local': {'activeModelId': 'deepseek-reasoner'},
      });

      expect(writeAttempts, 4);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey('grassbag_offline_history_v1'), isFalse);
      expect(prefs.containsKey('grassbag_startup_snapshot_v1'), isFalse);
    });

    test('headless environment without verified native plugin preserves SharedPreferences fallback',
        () async {
      // No MethodChannel mock installed -> isPluginVerified stays false.
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      GrassBagNativeBridge.instance.setPluginVerifiedForTest(false);

      await GrassBagStorage.instance.saveOfflineHistory({
        'local': {
          'sessions': {'s1': {'title': 'Headless Fallback'}},
        },
      });
      await GrassBagStorage.instance.saveStartupSnapshot({
        'local': {'activeModelId': 'headless-model'},
      });

      final loadedHistory = await GrassBagStorage.instance.loadOfflineHistory();
      final loadedSnapshot = await GrassBagStorage.instance.loadStartupSnapshot();
      expect(((loadedHistory['local'] as Map)['sessions'] as Map)['s1']['title'],
          'Headless Fallback');
      expect((loadedSnapshot['local'] as Map)['activeModelId'], 'headless-model');
    });
  });
}
