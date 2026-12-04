import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/archive_preview_utils.dart';
import 'package:grassbag/ui/common/file_preview_sheet.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/common/preview_highlight_utils.dart';

// ── Deterministic ZIP & TAR fixture builders (pure Dart) ─────────────────────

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

  final out = BytesBuilder()
    ..add(localOut.toBytes())
    ..add(centralBytes)
    ..add(eocd);
  return out.toBytes();
}

Uint8List _buildTarFixture(List<({String name, String text, bool isDir})> entries) {
  final out = BytesBuilder();
  for (final e in entries) {
    final data = utf8.encode(e.text);
    final hdr = Uint8List(512);
    final nameBytes = utf8.encode(e.name);
    hdr.setRange(0, nameBytes.length.clamp(0, 100), nameBytes);
    hdr.setRange(100, 108, ascii.encode(e.isDir ? '0000755\x00' : '0000644\x00'));
    hdr.setRange(108, 116, ascii.encode('0000000\x00'));
    hdr.setRange(116, 124, ascii.encode('0000000\x00'));
    final sizeOct = (e.isDir ? 0 : data.length).toRadixString(8).padLeft(11, '0');
    hdr.setRange(124, 136, ascii.encode('$sizeOct\x00'));
    hdr.setRange(136, 148, ascii.encode('14500000000\x00'));
    for (var i = 148; i < 156; i++) {
      hdr[i] = 0x20;
    }
    hdr[156] = e.isDir ? 0x35 : 0x30;
    hdr.setRange(257, 263, ascii.encode('ustar\x00'));
    hdr.setRange(263, 265, ascii.encode('00'));
    var sum = 0;
    for (final b in hdr) {
      sum += b;
    }
    hdr.setRange(148, 156, ascii.encode('${sum.toRadixString(8).padLeft(6, '0')}\x00 '));
    out.add(hdr);
    if (!e.isDir && data.isNotEmpty) {
      out.add(data);
      final rem = data.length % 512;
      if (rem != 0) out.add(Uint8List(512 - rem));
    }
  }
  out.add(Uint8List(1024));
  return out.toBytes();
}

void main() {
  group('Multi-format classification & utility parsers', () {
    test('classifies archives, html, md, text, office, pdf, audio/video, xml, jsonl, csv', () {
      expect(classifyPreviewFile('release.zip'), PreviewFileKind.archive);
      expect(classifyPreviewFile('backup.tar.gz'), PreviewFileKind.archive);
      expect(classifyPreviewFile('pkg.tgz'), PreviewFileKind.archive);
      expect(classifyPreviewFile('app.log.gz'), PreviewFileKind.archive);
      expect(classifyPreviewFile('demo.apk'), PreviewFileKind.archive);
      expect(classifyPreviewFile('bundle.7z'), PreviewFileKind.archive);
      expect(classifyPreviewFile('page.html'), PreviewFileKind.html);
      expect(classifyPreviewFile('index.htm'), PreviewFileKind.html);
      expect(classifyPreviewFile('guide.md'), PreviewFileKind.markdown);
      expect(classifyPreviewFile('notes.txt'), PreviewFileKind.text);
      expect(classifyPreviewFile('server.log'), PreviewFileKind.text);
      expect(classifyPreviewFile('subtitles.srt'), PreviewFileKind.text);
      expect(classifyPreviewFile('README'), PreviewFileKind.text);
      expect(classifyPreviewFile('report.docx'), PreviewFileKind.office);
      expect(classifyPreviewFile('sheet.xlsx'), PreviewFileKind.office);
      expect(classifyPreviewFile('slides.pptx'), PreviewFileKind.office);
      expect(classifyPreviewFile('memo.rtf'), PreviewFileKind.office);
      expect(classifyPreviewFile('manual.pdf'), PreviewFileKind.pdf);
      expect(classifyPreviewFile('voice.mp3'), PreviewFileKind.audio);
      expect(classifyPreviewFile('clip.mp4'), PreviewFileKind.video);
      expect(classifyPreviewFile('AndroidManifest.xml'), PreviewFileKind.xml);
      expect(classifyPreviewFile('events.jsonl'), PreviewFileKind.json);
      expect(classifyPreviewFile('events.ndjson'), PreviewFileKind.json);
      expect(classifyPreviewFile('data.tsv'), PreviewFileKind.csv);
      expect(classifyPreviewFile('module.wasm'), PreviewFileKind.binary);

      expect(detectCsvDelimiter('a;b;c\n1;2;3'), ';');
      expect(detectCsvDelimiter('a\tb\n1\t2', filename: 'x.tsv'), '\t');
      expect(detectCsvDelimiter('a,b\n1,2'), ',');

      final logSpan = highlightCodeLineIncremental(
        '2026-12-04T05:00:00Z ERROR Failed to bind port',
        'log',
        isDark: true,
        fontSize: 12,
      );
      expect(logSpan.span.toPlainText(), contains('ERROR'));
      expect((logSpan.span.children ?? const []).length, greaterThanOrEqualTo(3));
    });

    test('pure-Dart parses & extracts ZIP, TAR, TAR.GZ, GZIP and rejects zip-slip', () {
      final zip = _buildZipFixture([
        (name: 'docs/', text: '', deflate: false),
        (name: 'docs/说明.md', text: '# 你好压缩包\n\n支持预览', deflate: true),
        (name: 'plain.txt', text: 'hello stored', deflate: false),
        (name: '../escape.txt', text: 'blocked', deflate: false),
      ]);
      final zipList = parseArchiveBytes(zip, filename: 'demo.zip');
      expect(zipList.format, 'zip');
      expect(zipList.entries.any((e) => e.path == 'docs/说明.md'), isTrue);
      expect(zipList.entries.any((e) => e.path.contains('escape.txt')), isFalse);

      final extractedMd = extractArchiveEntryBytes(zip, 'docs/说明.md');
      expect(extractedMd, isNotNull);
      expect(utf8.decode(extractedMd!), '# 你好压缩包\n\n支持预览');
      expect(extractArchiveEntryBytes(zip, '../escape.txt'), isNull);

      final tar = _buildTarFixture([
        (name: 'web/', text: '', isDir: true),
        (name: 'web/index.html', text: '<h1>TAR</h1>', isDir: false),
      ]);
      final tarList = parseArchiveBytes(tar, filename: 'site.tar');
      expect(tarList.format, 'tar');
      expect(utf8.decode(extractArchiveEntryBytes(tar, 'web/index.html')!), '<h1>TAR</h1>');

      final tgz = Uint8List.fromList(gzip.encode(tar));
      final tgzList = parseArchiveBytes(tgz, filename: 'site.tar.gz');
      expect(tgzList.format, 'tar.gz');
      expect(utf8.decode(extractArchiveEntryBytes(tgz, 'web/index.html')!), '<h1>TAR</h1>');

      final gz = Uint8List.fromList(gzip.encode(utf8.encode('single gzip log line')));
      final gzList = parseArchiveBytes(gz, filename: 'app.log.gz');
      expect(gzList.format, 'gzip');
      expect(gzList.entries.first.path, 'app.log');
      expect(utf8.decode(extractArchiveEntryBytes(gz, 'app.log')!), 'single gzip log line');
    });

    test('extracts DOCX, XLSX, PPTX, RTF, UTF-16 BOM, XML, JSONL, and Binary Hex cleanly', () {
      // DOCX
      final docx = _buildZipFixture([
        (
          name: 'word/document.xml',
          text: '<w:document><w:body>'
              '<w:p><w:pPr><w:pStyle w:val="Heading1"/></w:pPr><w:r><w:t>项目报告</w:t></w:r></w:p>'
              '<w:p><w:r><w:rPr><w:b/></w:rPr><w:t>关键结论</w:t></w:r></w:p>'
              '<w:tbl><w:tr><w:tc><w:p><w:r><w:t>指标</w:t></w:r></w:p></w:tc>'
              '<w:tc><w:p><w:r><w:t>数值</w:t></w:r></w:p></w:tc></w:tr>'
              '<w:tr><w:tc><w:p><w:r><w:t>耗时</w:t></w:r></w:p></w:tc>'
              '<w:tc><w:p><w:r><w:t>1.2s</w:t></w:r></w:p></w:tc></w:tr></w:tbl>'
              '</w:body></w:document>',
          deflate: true,
        ),
      ]);
      final md = extractDocxMarkdown(docx);
      expect(md, isNotNull);
      expect(md, contains('# 项目报告'));
      expect(md, contains('**关键结论**'));
      expect(md, contains('| 指标 | 数值 |'));

      // XLSX
      final xlsx = _buildZipFixture([
        (
          name: 'xl/workbook.xml',
          text: '<workbook><sheets><sheet name="概览" r:id="rId1"/></sheets></workbook>',
          deflate: true,
        ),
        (
          name: 'xl/_rels/workbook.xml.rels',
          text: '<Relationships><Relationship Id="rId1" Target="worksheets/sheet1.xml"/></Relationships>',
          deflate: true,
        ),
        (
          name: 'xl/sharedStrings.xml',
          text: '<sst><si><t>姓名</t></si><si><t>分数</t></si></sst>',
          deflate: true,
        ),
        (
          name: 'xl/worksheets/sheet1.xml',
          text: '<worksheet><sheetData>'
              '<row r="1"><c r="A1" t="s"><v>0</v></c><c r="C1" t="s"><v>1</v></c></row>'
              '<row r="2"><c r="A2" t="inlineStr"><is><t>Alice</t></is></c><c r="C2"><v>98</v></c></row>'
              '</sheetData></worksheet>',
          deflate: true,
        ),
      ]);
      final sheets = extractXlsxSheets(xlsx);
      expect(sheets.length, 1);
      expect(sheets.first.name, '概览');
      expect(sheets.first.rows[0], ['姓名', '', '分数']);
      expect(sheets.first.rows[1], ['Alice', '', '98']);

      // PPTX
      final pptx = _buildZipFixture([
        (
          name: 'ppt/slides/slide1.xml',
          text: '<p:sld><p:cSld><p:spTree>'
              '<p:sp><p:nvSpPr><p:nvPr><p:ph type="title"/></p:nvPr></p:nvSpPr>'
              '<p:txBody><a:p><a:r><a:t>季度复盘</a:t></a:r></a:p></p:txBody></p:sp>'
              '<p:sp><p:txBody><a:p><a:r><a:t>核心要点 A</a:t></a:r></a:p></p:txBody></p:sp>'
              '</p:spTree></p:cSld></p:sld>',
          deflate: true,
        ),
      ]);
      final slides = extractPptxSlides(pptx);
      expect(slides.length, 1);
      expect(slides.first.title, '季度复盘');
      expect(slides.first.lines, ['核心要点 A']);

      // RTF
      final rtf = extractRtfPlainText(r'{\rtf1\ansi{\fonttbl\f0 Arial;}\u20320?Hello\par Line 2}');
      expect(rtf, contains('你Hello'));
      expect(rtf, contains('Line 2'));

      // UTF-16 LE BOM smart decode
      final utf16Bytes = Uint8List.fromList([0xFF, 0xFE, 0x48, 0x00, 0x69, 0x00]);
      expect(looksLikeBinaryBytesSmart(utf16Bytes), isFalse);
      expect(decodeTextBytesSmart(utf16Bytes), 'Hi');

      // XML & JSONL pretty formatters
      final xmlPretty = prettyFormatXml('<root><item id="1">ok</item><empty/></root>');
      expect(xmlPretty, contains('  <item id="1">ok</item>'));
      final jsonlPretty = prettyFormatJsonOrJsonl('{"a":1}\n{"b":2}\n', isJsonl: true);
      expect(jsonlPretty, contains('// #1'));
      expect(jsonlPretty, contains('"b": 2'));

      // Binary magic & Hex dump
      final wasm = Uint8List.fromList([0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00]);
      expect(detectBinaryMagicLabel(wasm, filename: 'app.wasm'), contains('WebAssembly'));
      final hexLines = formatHexDumpLines(wasm);
      expect(hexLines.first, startsWith('00000000  00 61 73 6D'));
      expect(hexLines.first, contains('|.asm....|'));
    });
  });

  group('Unified preview sheet widget flows', () {
    Future<BuildContext> pumpHost(WidgetTester tester, ProviderContainer container) async {
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      late BuildContext hostCtx;
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            navigatorKey: grassBagNavigatorKey,
            theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
            home: Scaffold(
              body: Builder(
                builder: (ctx) {
                  hostCtx = ctx;
                  return const SizedBox.expand();
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return hostCtx;
    }

    testWidgets('ZIP archive browser drills down and opens nested Markdown preview', (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final hostCtx = await pumpHost(tester, container);

      final zip = _buildZipFixture([
        (name: 'docs/hello.md', text: '# 内嵌文档标题\n\n从压缩包直接打开。', deflate: true),
        (name: 'index.html', text: '<html><body><h1>HTML Inside</h1></body></html>', deflate: false),
      ]);

      showMemoryFilePreviewSheet(
        hostCtx,
        name: 'release.zip',
        bytes: zip,
        mimeType: 'application/zip',
      );
      await tester.pumpAndSettle();

      expect(find.text('release.zip'), findsOneWidget);
      expect(find.text('docs/'), findsOneWidget);
      expect(find.text('index.html'), findsOneWidget);

      // Navigate into `docs/` folder
      await tester.tap(find.text('docs/'));
      await tester.pumpAndSettle();
      expect(find.text('根目录'), findsOneWidget);
      expect(find.text('hello.md'), findsOneWidget);

      // Tap `hello.md` -> opens nested memory preview sheet rendering Markdown!
      await tester.tap(find.text('hello.md'));
      await tester.pumpAndSettle();
      expect(find.textContaining('内嵌文档标题', findRichText: true), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('HTML, SVG, Markdown frontmatter, Plain Text reading, DOCX, and Binary Hex views render cleanly', (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final hostCtx = await pumpHost(tester, container);

      // 1. HTML preview <-> source toggle
      showMemoryFilePreviewSheet(
        hostCtx,
        name: 'landing.html',
        bytes: Uint8List.fromList(utf8.encode('<html><head><title>欢迎页</title></head><body><h1>Hello HTML</h1></body></html>')),
        mimeType: 'text/html',
      );
      await tester.pumpAndSettle();
      expect(find.text('源码'), findsOneWidget);
      await tester.tap(find.text('源码'));
      await tester.pumpAndSettle();
      expect(find.text('网页预览'), findsOneWidget);
      await tester.tap(find.byIcon(CupertinoIcons.xmark));
      await tester.pumpAndSettle();

      // 2. SVG preview <-> source toggle
      showMemoryFilePreviewSheet(
        hostCtx,
        name: 'badge.svg',
        bytes: Uint8List.fromList(utf8.encode('<svg viewBox="0 0 24 24"><circle cx="12" cy="12" r="10"/></svg>')),
        mimeType: 'image/svg+xml',
      );
      await tester.pumpAndSettle();
      expect(find.text('源码'), findsOneWidget);
      await tester.tap(find.text('源码'));
      await tester.pumpAndSettle();
      expect(find.text('矢量预览'), findsOneWidget);
      await tester.tap(find.byIcon(CupertinoIcons.xmark));
      await tester.pumpAndSettle();

      // 3. Markdown YAML frontmatter + A+/A- font stepper
      showMemoryFilePreviewSheet(
        hostCtx,
        name: 'post.md',
        bytes: Uint8List.fromList(utf8.encode('---\ntitle: 预览指南\nauthor: GrassBag\n---\n# 正文标题\n\n支持多种格式。')),
        mimeType: 'text/markdown',
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('预览指南', findRichText: true), findsOneWidget);
      expect(find.text('A+'), findsOneWidget);
      await tester.tap(find.byIcon(CupertinoIcons.xmark));
      await tester.pumpAndSettle();

      // 4. Plain text defaults to reading view with switch to line-numbered source
      showMemoryFilePreviewSheet(
        hostCtx,
        name: 'notes.txt',
        bytes: Uint8List.fromList(utf8.encode('第一段纯文本内容。\n\n第二段内容。')),
        mimeType: 'text/plain',
      );
      await tester.pumpAndSettle();
      expect(find.text('行号视图'), findsOneWidget);
      await tester.tap(find.text('行号视图'));
      await tester.pumpAndSettle();
      expect(find.text('阅读视图'), findsOneWidget);
      expect(find.text('自动换行'), findsOneWidget);
      await tester.tap(find.byIcon(CupertinoIcons.xmark));
      await tester.pumpAndSettle();

      // 5. DOCX native preview + package browser toggle
      final docx = _buildZipFixture([
        (
          name: 'word/document.xml',
          text: '<w:document><w:body><w:p><w:pPr><w:pStyle w:val="Heading1"/></w:pPr><w:r><w:t>合同摘要</w:t></w:r></w:p></w:body></w:document>',
          deflate: true,
        ),
      ]);
      showMemoryFilePreviewSheet(
        hostCtx,
        name: 'contract.docx',
        bytes: docx,
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('合同摘要', findRichText: true), findsOneWidget);
      expect(find.text('包内容'), findsOneWidget);
      await tester.tap(find.byIcon(CupertinoIcons.xmark));
      await tester.pumpAndSettle();

      // 6. Binary Hex Inspector
      final wasm = Uint8List.fromList([0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00]);
      showMemoryFilePreviewSheet(
        hostCtx,
        name: 'kernel.wasm',
        bytes: wasm,
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('WebAssembly'), findsOneWidget);
      await tester.tap(find.text('Hex 视图'));
      await tester.pumpAndSettle();
      expect(find.textContaining('00000000', findRichText: true), findsOneWidget);
      expect(find.text('复制 Hex'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
