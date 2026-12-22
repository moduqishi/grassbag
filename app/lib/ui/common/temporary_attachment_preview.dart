import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/native_bridge.dart';
import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import 'archive_preview_utils.dart';
import 'grassbag_sheets.dart';
import 'preview_highlight_utils.dart';
import 'temporary_attachment_image.dart';

/// Capture the owner before opening an overlay. Never infer privacy from the
/// active chat after a download or transition has already started.
ChatSessionScope? androidTemporaryPreviewOwner(BuildContext context) {
  if (!GrassBagNativeBridge.instance.isAndroidNative) return null;
  return currentTemporaryPreviewOwner(context);
}

/// An explicitly tagged private preview uses the current chat scope on every
/// platform. Do not make untagged platform entry points opt in implicitly.
ChatSessionScope? currentTemporaryPreviewOwner(BuildContext context) {
  if (!context.mounted) return null;
  final owner = ProviderScope.containerOf(context, listen: false)
      .read(appProvider)
      .chatScope;
  return owner.temporary ? owner : null;
}

void showAndroidTemporaryAttachmentPreview(
  BuildContext context, {
  required ChatSessionScope owner,
  required String name,
  required PreviewFileKind kind,
  int? expectedBytes,
  Future<Uint8List?> Function()? readBytes,
}) {
  unawaited(showGrassBagSheet<void>(
    context,
    title: '临时附件预览',
    icon: previewFileIcon(name),
    expandable: true,
    initialExpanded: true,
    scrollableBody: false,
    bodyBuilder: (_) => _TemporaryAttachmentPreview(
      owner: owner,
      name: name,
      kind: kind,
      expectedBytes: expectedBytes,
      readBytes: readBytes,
    ),
  ));
}

void showTemporaryImageGallery(
  BuildContext context, {
  required ChatSessionScope owner,
  required List<({String name, Uint8List? bytes})> images,
  required int initialIndex,
}) {
  if (images.isEmpty) return;
  final index = initialIndex.clamp(0, images.length - 1);
  unawaited(showGrassBagSheet<void>(
    context,
    title: '临时图片预览',
    icon: CupertinoIcons.photo,
    expandable: true,
    initialExpanded: true,
    scrollableBody: false,
    bodyBuilder: (_) => _TemporaryAttachmentPreview(
      owner: owner,
      name: images[index].name,
      kind: PreviewFileKind.rasterImage,
      images: images,
      initialIndex: index,
    ),
  ));
}

class _TemporaryAttachmentPreview extends ConsumerStatefulWidget {
  const _TemporaryAttachmentPreview({
    required this.owner,
    required this.name,
    required this.kind,
    this.expectedBytes,
    this.readBytes,
    this.images,
    this.initialIndex = 0,
  });

  final ChatSessionScope owner;
  final String name;
  final PreviewFileKind kind;
  final int? expectedBytes;
  final Future<Uint8List?> Function()? readBytes;
  final List<({String name, Uint8List? bytes})>? images;
  final int initialIndex;

  @override
  ConsumerState<_TemporaryAttachmentPreview> createState() =>
      _TemporaryAttachmentPreviewState();
}

class _TemporaryAttachmentPreviewState
    extends ConsumerState<_TemporaryAttachmentPreview> {
  static const _maxTextBytes = 64 * 1024;

  ui.Image? _image;
  String? _text;
  String? _problem;
  bool _loading = true;
  bool _truncated = false;
  bool _dismissScheduled = false;
  PageController? _pages;
  int _activePage = 0;

  bool get _hasOwner {
    if (!mounted) return false;
    try {
      return ref.read(appProvider).chatScope == widget.owner;
    } on StateError {
      return false;
    }
  }

  bool get _sourceOnly => switch (widget.kind) {
        PreviewFileKind.html ||
        PreviewFileKind.svg ||
        PreviewFileKind.markdown ||
        PreviewFileKind.code ||
        PreviewFileKind.json ||
        PreviewFileKind.csv ||
        PreviewFileKind.xml ||
        PreviewFileKind.text =>
          true,
        _ => false,
      };

  @override
  void initState() {
    super.initState();
    final images = widget.images;
    if (images != null) {
      _loading = false;
      _activePage = widget.initialIndex;
      _pages = PageController(initialPage: _activePage, keepPage: false);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (!_hasOwner) {
        _retire();
      } else if (images == null) {
        unawaited(_read());
      }
    });
  }

  @override
  void dispose() {
    _pages?.dispose();
    _image?.dispose();
    super.dispose();
  }

  void _retire() {
    if (_dismissScheduled) return;
    _dismissScheduled = true;
    final route = ModalRoute.of(context);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // Remove this route, even when another overlay has been opened above it.
      // Navigator.pop() could close a newer chat's sheet instead.
      if (route != null && route.isActive) route.navigator?.removeRoute(route);
    });
  }

  Future<void> _read() async {
    if (!_sourceOnly && widget.kind != PreviewFileKind.rasterImage) {
      setState(() {
        _loading = false;
        _problem = '临时模式暂不支持此格式的预览';
      });
      return;
    }
    if ((widget.expectedBytes ?? 0) > temporaryAttachmentMaxInputBytes) {
      _rejectLarge();
      return;
    }
    final fetch = widget.readBytes;
    if (fetch == null) {
      setState(() {
        _loading = false;
        _problem = '临时预览不会自动打开外部图片';
      });
      return;
    }
    try {
      final data = await fetch();
      if (!_hasOwner) return;
      if (data == null || (widget.kind == PreviewFileKind.rasterImage && data.isEmpty)) {
        throw const FormatException();
      }
      if (data.lengthInBytes > temporaryAttachmentMaxInputBytes) {
        _rejectLarge();
        return;
      }
      if (widget.kind == PreviewFileKind.rasterImage) {
        final decoded = await decodeTemporaryAttachmentFrame(
          data,
          stillOwned: () => _hasOwner,
        );
        if (!_hasOwner) {
          decoded.dispose();
          return;
        }
        setState(() {
          _image = decoded;
          _loading = false;
        });
      } else {
        final text = decodeTextBytesSmart(
          Uint8List.sublistView(
            data,
            0,
            math.min(_maxTextBytes, data.lengthInBytes),
          ),
        );
        setState(() {
          _text = text;
          _truncated = data.lengthInBytes > _maxTextBytes;
          _loading = false;
        });
      }
    } catch (_) {
      if (!_hasOwner) return;
      setState(() {
        _loading = false;
        _problem = '暂无法读取该临时附件';
      });
    }
  }

  void _rejectLarge() {
    setState(() {
      _loading = false;
      _problem = '附件太大，无法在临时模式下预览';
    });
  }

  Widget _buildGallery(List<({String name, Uint8List? bytes})> images) {
    return PageView.builder(
      controller: _pages,
      itemCount: images.length,
      onPageChanged: (index) => setState(() => _activePage = index),
      itemBuilder: (context, index) {
        final item = images[index];
        final bytes = item.bytes;
        final t = GrassBagTokens.of(context);
        return Semantics(
          label: item.name,
          child: bytes == null
              ? Center(
                  child:
                      Text('临时预览不会自动打开外部图片', style: TextStyle(color: t.text2)),
                )
              : InteractiveViewer(
                  maxScale: 4,
                  child: SizedBox.expand(
                    child: TemporaryAttachmentRaster(
                      owner: widget.owner,
                      bytes: bytes,
                      fallback: Center(
                        child: Icon(CupertinoIcons.photo, color: t.text3),
                      ),
                    ),
                  ),
                ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final owner = ref.watch(appProvider.select((s) => s.chatScope));
    if (owner != widget.owner) {
      _retire();
      return const SizedBox.shrink();
    }
    final t = GrassBagTokens.of(context);
    final image = _image;
    final images = widget.images;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 4, 14, 10),
          child: Column(
            children: [
              Text(
                images?[_activePage].name ?? widget.name,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: t.text, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 3),
              Text(
                images != null && images.length > 1
                    ? '${_activePage + 1} / ${images.length} · 仅在当前对话内预览'
                    : _truncated
                        ? '仅显示前 64 KB · 不保存或分享'
                        : '仅在当前对话内预览',
                style: TextStyle(color: t.text3, fontSize: 12),
              ),
            ],
          ),
        ),
        Expanded(
          child: images != null
              ? _buildGallery(images)
              : _loading
                  ? const Center(child: GrassBagActivityIndicator())
                  : image != null
                      ? InteractiveViewer(
                          maxScale: 4,
                          child: SizedBox.expand(
                            child: RawImage(image: image, fit: BoxFit.contain),
                          ),
                        )
                      : _text != null
                          ? SingleChildScrollView(
                              padding: const EdgeInsets.all(14),
                              child: Align(
                                alignment: Alignment.topLeft,
                                child: Text(
                                  _text!,
                                  style: TextStyle(color: t.text, height: 1.5),
                                ),
                              ),
                            )
                          : Center(
                              child: Text(
                                _problem!,
                                style: TextStyle(color: t.text2),
                                textAlign: TextAlign.center,
                              ),
                            ),
        ),
      ],
    );
  }
}
