import 'dart:async';
import 'dart:convert';
import 'dart:typed_data' show BytesBuilder;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/composer_bar.dart';
import 'package:grassbag/ui/chat/turn_process_widget.dart';
import 'package:grassbag/ui/common/file_preview_panes.dart';
import 'package:grassbag/ui/common/file_preview_sheet.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/common/preview_webview_pane.dart';
import 'package:shared_preferences/shared_preferences.dart';

final _photo = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAIAAAAmkwkpAAAACXBIWXMAAAPoAAAD6AG1e1Jr'
  'AAAAEElEQVQImWMIat0IRwzEcQB3YhiBChxn8QAAAABJRU5ErkJggg==',
);

// One flat gray component; two zero Huffman bits per 8×8 block.
// Bounded CI fixture with actual 4032×3024 geometry; no external assets.
Uint8List _solidJpeg(int width, int height) {
  final bytes = BytesBuilder()..add([255, 216]);
  void segment(int type, List<int> payload) {
    final length = payload.length + 2;
    bytes
      ..add([255, type, length >> 8, length & 255])
      ..add(payload);
  }

  segment(219, [0, ...List<int>.filled(64, 1)]);
  segment(192, [
    8,
    height >> 8,
    height & 255,
    width >> 8,
    width & 255,
    1,
    1,
    0x11,
    0,
  ]);
  segment(196, [
    0,
    1,
    ...List<int>.filled(15, 0),
    0,
    16,
    1,
    ...List<int>.filled(15, 0),
    0,
  ]);
  segment(218, [1, 1, 0, 0, 63, 0]);
  final scanBits = 2 * ((width + 7) ~/ 8) * ((height + 7) ~/ 8);
  final scan = Uint8List((scanBits + 7) ~/ 8);
  if (scanBits % 8 != 0) scan.last = (1 << (8 - scanBits % 8)) - 1;
  bytes
    ..add(scan)
    ..add([255, 217]);
  return bytes.takeBytes();
}

class _PreviewController extends GrassBagController {
  final attachments = <(String, String?)>[];
  Completer<Uint8List?>? pending;

  void temporarySession(String sid) {
    state = state.copyWith(
      activeSessionId: sid,
      isTemporaryChat: true,
      sessionRenderGen: state.sessionRenderGen + 1,
    );
  }

  @override
  Future<Uint8List?> downloadSessionAttachment(
    String attachmentId, {
    String? sessionId,
    String? mediaType,
    int? sizeBytes,
    int? width,
    int? height,
  }) {
    attachments.add((attachmentId, sessionId));
    return pending?.future ?? Future.value(Uint8List.fromList([65]));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const native = MethodChannel('dev.grassbag/native');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late ProviderContainer container;
  late _PreviewController controller;
  late List<MethodCall> nativeCalls;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagController.disableAutoAppUpdateCheck = true;
    controller = _PreviewController();
    container = ProviderContainer(
      overrides: [appProvider.overrideWith((_) => controller)],
    );
    nativeCalls = [];
    messenger.setMockMethodCallHandler(native, (call) async {
      nativeCalls.add(call);
      return null;
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(native, null);
    container.dispose();
    GrassBagController.disableAutoAppUpdateCheck = false;
    debugResetRememberedImagePreviewSurface();
  });

  Future<BuildContext> launch(
    WidgetTester tester, {
    bool temporary = true,
    Widget? child,
  }) async {
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    // Eagerly mount the override so ProviderContainer owns its lifetime.
    container.read(appProvider);
    if (temporary) controller.temporarySession('temporary-fixture');
    late BuildContext context;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          navigatorKey: grassBagNavigatorKey,
          theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light)
              .toMaterialTheme(),
          home: Scaffold(
            body: Builder(
              builder: (ctx) {
                context = ctx;
                return child ?? const SizedBox.expand();
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return context;
  }

  for (final (name, mime, content, ordinaryType) in [
    ('private-audio.mp3', 'audio/mpeg', 'ID3-synthetic', MediaWebPreviewPane),
    ('private-video.mp4', 'video/mp4', 'ftyp-synthetic', MediaWebPreviewPane),
    ('private-file.pdf', 'application/pdf', '%PDF-1.7', NativePdfPreviewPane),
    (
      'private-document.html',
      'text/html',
      '<p>synthetic html</p>',
      HtmlWebPreviewPane
    ),
    (
      'private-vector.svg',
      'image/svg+xml',
      '<svg><title>synthetic vector</title></svg>',
      SvgVectorPreviewPane
    ),
  ]) {
    testWidgets('temporary $name bypasses file or shared-WebView preview',
        (tester) async {
      final context = await launch(tester);
      showMemoryFilePreviewSheet(
        context,
        name: name,
        mimeType: mime,
        bytes: Uint8List.fromList(utf8.encode(content)),
      );
      await tester.pumpAndSettle();
      expect(find.text(name), findsOneWidget);
      expect(find.byType(ordinaryType), findsNothing);
      expect(find.text('仅在当前对话内预览'), findsOneWidget);
      expect(find.text('分享 / 导出'), findsNothing);
      expect(nativeCalls.where((c) => c.method.startsWith('pdf.')), isEmpty);
      if (ordinaryType == SvgVectorPreviewPane ||
          ordinaryType == HtmlWebPreviewPane) {
        expect(find.text(content), findsOneWidget);
      } else {
        expect(find.text('临时模式暂不支持此格式的预览'), findsOneWidget);
      }
    });
    testWidgets('ordinary $name keeps its existing preview', (tester) async {
      final context = await launch(tester, temporary: false);
      showMemoryFilePreviewSheet(
        context,
        name: name,
        mimeType: mime,
        bytes: Uint8List.fromList(utf8.encode(content)),
      );
      await tester.pumpAndSettle();
      expect(find.byType(ordinaryType), findsOneWidget);
    });
  }

  testWidgets(
      'private Markdown stays text; no remote, workspace or clipboard action',
      (tester) async {
    final context = await launch(tester);
    const md =
        '# Synthetic\n\n![external](https://invalid.invalid/image.png)\n![workspace](./example.png)';
    showMemoryFilePreviewSheet(
      context,
      name: 'safety.md',
      bytes: Uint8List.fromList(utf8.encode(md)),
    );
    await tester.pumpAndSettle();
    expect(find.text(md), findsOneWidget);
    expect(find.byType(SelectableText), findsNothing);
    expect(find.text('分享 / 导出'), findsNothing);
    expect(
        tester
            .widgetList<Image>(find.byType(Image))
            .map((w) => w.image)
            .whereType<NetworkImage>(),
        isEmpty);
  });

  testWidgets(
      'too-large text input is rejected before building an ordinary viewer',
      (tester) async {
    final context = await launch(tester);
    showMemoryFilePreviewSheet(context,
        name: 'too-large.txt', bytes: Uint8List(4 * 1024 * 1024 + 1));
    await tester.pumpAndSettle();
    expect(find.text('附件太大，无法在临时模式下预览'), findsOneWidget);
    expect(find.text('分享 / 导出'), findsNothing);
  });

  testWidgets(
      'unsupported uploaded private attachment never requests its bytes',
      (tester) async {
    final context = await launch(tester);
    showSessionAttachmentPreviewSheet(
      context,
      name: 'upload.mp3',
      attachmentId: 'synthetic',
      sessionId: 'temporary-fixture',
    );
    await tester.pumpAndSettle();
    expect(controller.attachments, isEmpty);
    expect(find.text('临时模式暂不支持此格式的预览'), findsOneWidget);
  });

  testWidgets('known oversize uploaded private attachment never requests bytes',
      (tester) async {
    final context = await launch(tester);
    showSessionAttachmentPreviewSheet(
      context,
      name: 'upload.txt',
      attachmentId: 'larger',
      sessionId: 'temporary-fixture',
      sizeBytes: 4 * 1024 * 1024 + 1,
    );
    await tester.pumpAndSettle();
    expect(controller.attachments, isEmpty);
    expect(find.text('附件太大，无法在临时模式下预览'), findsOneWidget);
  });

  testWidgets('private attachment belongs to exactly one active scope',
      (tester) async {
    final context = await launch(tester);
    showSessionAttachmentPreviewSheet(
      context,
      name: 'other.txt',
      attachmentId: 'wrong',
      sessionId: 'previous',
    );
    await tester.pumpAndSettle();
    expect(controller.attachments, isEmpty);
    expect(find.text('other.txt'), findsNothing);
    showSessionAttachmentPreviewSheet(
      context,
      name: 'same.txt',
      attachmentId: 'allowed',
      sessionId: 'temporary-fixture',
    );
    await tester.pumpAndSettle();
    expect(controller.attachments, [('allowed', 'temporary-fixture')]);
    expect(find.text('A'), findsOneWidget);
  });

  testWidgets('only old preview is retired before a late private response',
      (tester) async {
    final context = await launch(tester);
    controller.pending = Completer<Uint8List?>();
    showSessionAttachmentPreviewSheet(
      context,
      name: 'old.txt',
      attachmentId: 'old',
      sessionId: 'temporary-fixture',
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 280));
    expect(controller.attachments, [('old', 'temporary-fixture')]);
    final other = Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('new dialog'))),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    controller.temporarySession('next-private-fixture');
    await tester.pump();
    await tester.pump();
    controller.pending!
        .complete(Uint8List.fromList(utf8.encode('old response')));
    await tester.pumpAndSettle();
    expect(find.text('new dialog'), findsOneWidget);
    expect(find.text('old.txt', skipOffstage: false), findsNothing);
    expect(find.text('old response', skipOffstage: false), findsNothing);
    Navigator.of(context).pop();
    await tester.pumpAndSettle();
    await other;
  });

  testWidgets(
      'private image preview renders without process-wide cache or export',
      (tester) async {
    final context = await launch(tester);
    showImagePreviewDialog(context,
        bytes: _photo, title: 'synthetic-frame.png');
    for (var n = 0; n < 16 && find.byType(RawImage).evaluate().isEmpty; n++) {
      await tester.pump(const Duration(milliseconds: 20));
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
    }
    await tester.pumpAndSettle();
    final rendered = tester.widget<RawImage>(find.byType(RawImage)).image!;
    expect(rendered.width, 4);
    expect(rendered.height, 4);
    expect(PaintingBinding.instance.imageCache.containsKey(MemoryImage(_photo)),
        isFalse);
    expect(find.text('保存'), findsNothing);
    expect(find.text('分享'), findsNothing);
    controller.temporarySession('new-private');
    await tester.pumpAndSettle();
    expect(find.text('synthetic-frame.png'), findsNothing);
    expect(rendered.debugDisposed, isTrue);
    expect(_photo[0], 137);
  });

  testWidgets(
      'temporary image URL uses a local explanation, not a network request',
      (tester) async {
    final context = await launch(tester);
    showImagePreviewDialog(context,
        url: 'https://invalid.invalid/synthetic.jpg', title: 'external');
    await tester.pumpAndSettle();
    expect(find.text('临时预览不会自动打开外部图片'), findsOneWidget);
    expect(find.byType(Image), findsNothing);
  });

  Future<void> waitFrame(
    WidgetTester tester,
    bool Function(RawImage) matches,
  ) async {
    for (var i = 0; i < 50; i++) {
      await tester.pump(const Duration(milliseconds: 25));
      if (tester.widgetList<RawImage>(find.byType(RawImage)).any(matches)) {
        return;
      }
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
    }
    expect(tester.widgetList<RawImage>(find.byType(RawImage)).any(matches),
        isTrue);
  }

  testWidgets(
      'temporary gallery swipes and decodes a 4032×3024 JPEG at display size',
      (tester) async {
    final context = await launch(tester);
    showImagePreviewDialog(context, items: [
      GrassBagImagePreviewItem(bytes: _photo, title: 'first synthetic image'),
      GrassBagImagePreviewItem(
          bytes: _solidJpeg(4032, 3024), title: 'second synthetic image'),
    ]);
    await waitFrame(tester, (w) => w.image?.width == 4);
    await tester.pumpAndSettle();
    await tester.fling(find.byType(PageView), const Offset(-290, 0), 1200);
    await waitFrame(
        tester, (w) => w.image?.width == 2048 && w.image?.height == 1536);
    expect(find.text('second synthetic image'), findsOneWidget);
    expect(find.text('分享'), findsNothing);
    expect(PaintingBinding.instance.imageCache.containsKey(MemoryImage(_photo)),
        isFalse);
  });

  testWidgets('temporary plain text preserves UTF-16LE BOM and Chinese',
      (tester) async {
    final context = await launch(tester);
    const text = 'UTF‑16 临时文档';
    final bytes = Uint8List.fromList([
      0xff,
      0xfe,
      for (final char in text.codeUnits) ...[char & 255, char >> 8],
    ]);
    showMemoryFilePreviewSheet(context, name: 'synthetic.txt', bytes: bytes);
    await tester.pumpAndSettle();
    expect(find.text(text), findsOneWidget);
    expect(find.byType(SelectableText), findsNothing);
  });

  for (final temporary in [false, true]) {
    testWidgets(
        'sent raster thumbnails use a private cache only in temporary chat: $temporary',
        (tester) async {
      final fixture = Uint8List.fromList(_photo);
      final turn = NormalizedTurn(
        turnId: 'fixture-photo-turn',
        status: 'completed',
        userMessage: NormalizedUserMessage(
          id: 'fixture-sent',
          text: 'synthetic image',
          attachments: [
            {
              'name': 'sent.png',
              'mimeType': 'image/png',
              'previewBytes': fixture
            },
          ],
        ),
      );
      await launch(tester,
          temporary: temporary,
          child: SingleChildScrollView(
            child: TurnView(turn: turn, onOpenTerminal: () {}),
          ));
      await waitFrame(tester, (w) => w.image?.width == 4);
      final key =
          await ResizeImage.resizeIfNeeded(76, null, MemoryImage(fixture))
              .obtainKey(ImageConfiguration.empty);
      expect(PaintingBinding.instance.imageCache.containsKey(key), !temporary);
      await tester.pumpAndSettle();
    });
  }

  testWidgets(
      'pending temporary photo closes its captured tap even before the next frame',
      (tester) async {
    final text = TextEditingController();
    final focus = FocusNode();
    addTearDown(text.dispose);
    addTearDown(focus.dispose);
    await launch(tester,
        child: Align(
          alignment: Alignment.bottomCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 410, maxHeight: 500),
            child: ChatComposerDock(
                controller: text, focusNode: focus, onOpenTerminal: () {}),
          ),
        ));
    controller.addPendingAttachment(ComposerAttachment(
      id: 'synthetic-old-tile',
      name: 'retired-photo.png',
      mimeType: 'image/png',
      sizeBytes: _photo.lengthInBytes,
      bytes: _photo,
    ));
    await waitFrame(tester, (w) => w.image?.width == 4);
    final tile =
        find.byWidgetPredicate((w) => w is RawImage && w.image?.width == 4);
    final gesture = find
        .ancestor(
            of: tile,
            matching: find.byWidgetPredicate(
              (w) => w is GestureDetector && w.onTap != null,
            ))
        .first;
    final previousTap = tester.widget<GestureDetector>(gesture).onTap!;
    controller.exitTemporaryChat(silent: true);
    previousTap();
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(find.text('retired-photo.png'), findsNothing);
    expect(find.text('保存'), findsNothing);
    expect(find.text('分享'), findsNothing);
  });

  testWidgets('ordinary image lightbox retains save and share', (tester) async {
    final context = await launch(tester, temporary: false);
    showImagePreviewDialog(context, bytes: _photo, title: 'ordinary');
    await tester.pumpAndSettle();
    expect(find.text('保存'), findsOneWidget);
    expect(find.text('分享'), findsOneWidget);
  });
}
