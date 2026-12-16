import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/app_state.dart';

const temporaryAttachmentMaxInputBytes = 4 * 1024 * 1024;
const _maxSourcePixels = 16 * 1024 * 1024;
const _maxSourceEdge = 8192;
Future<void>? _decodeTail;
int _decodesPending = 0;

Future<ui.Image> decodeTemporaryAttachmentFrame(
  Uint8List bytes, {
  int maxEdge = 2048,
  required bool Function() stillOwned,
}) async {
  if (_decodesPending >= 16 || !stillOwned()) throw const FormatException();
  // A JPEG decoder can temporarily hold the source resolution despite
  // a smaller requested output. Only one codec runs at once, and its
  // queue never grows indefinitely while a long list scrolls.
  final previous = _decodeTail;
  final done = Completer<void>();
  _decodeTail = done.future;
  _decodesPending++;
  try {
    if (previous != null) await previous;
    if (!stillOwned()) throw const FormatException();
    return await _decodeFrame(bytes, maxEdge);
  } finally {
    if (--_decodesPending == 0) _decodeTail = null;
    done.complete();
  }
}

Future<ui.Image> _decodeFrame(Uint8List bytes, int maxEdge) async {
  if (bytes.isEmpty || bytes.lengthInBytes > temporaryAttachmentMaxInputBytes) {
    throw const FormatException();
  }
  final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
  try {
    final descriptor = await ui.ImageDescriptor.encoded(buffer);
    try {
      final w = descriptor.width;
      final h = descriptor.height;
      if (w < 1 ||
          h < 1 ||
          w > _maxSourceEdge ||
          h > _maxSourceEdge ||
          w * h > _maxSourcePixels) {
        throw const FormatException();
      }
      final large = math.max(w, h);
      final limit = maxEdge.clamp(32, 2048);
      final codec = await descriptor.instantiateCodec(
        targetWidth:
            large <= limit ? w : math.max(1, (w * limit / large).round()),
        targetHeight:
            large <= limit ? h : math.max(1, (h * limit / large).round()),
      );
      try {
        return (await codec.getNextFrame()).image;
      } finally {
        codec.dispose();
      }
    } finally {
      descriptor.dispose();
    }
  } finally {
    buffer.dispose();
  }
}

/// A lease-owned decoded frame, not an ImageProvider. There is no shared
/// ImageCache entry or network URL, even when the original bytes are reused.
class TemporaryAttachmentRaster extends ConsumerStatefulWidget {
  const TemporaryAttachmentRaster({
    super.key,
    required this.owner,
    required this.bytes,
    required this.fallback,
    this.maxEdge = 2048,
    this.fit = BoxFit.contain,
  });

  final ChatSessionScope owner;
  final Uint8List bytes;
  final Widget fallback;
  final int maxEdge;
  final BoxFit fit;

  @override
  ConsumerState<TemporaryAttachmentRaster> createState() =>
      _TemporaryAttachmentRasterState();
}

class _TemporaryAttachmentRasterState
    extends ConsumerState<TemporaryAttachmentRaster> {
  ui.Image? _image;
  int _revision = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant TemporaryAttachmentRaster oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.owner != widget.owner ||
        !identical(oldWidget.bytes, widget.bytes) ||
        oldWidget.maxEdge != widget.maxEdge) {
      _retire();
      unawaited(_load());
    }
  }

  bool _owns(ChatSessionScope owner, int revision) {
    if (!mounted || revision != _revision || owner != widget.owner) {
      return false;
    }
    try {
      return ref.read(appProvider).chatScope == owner;
    } on StateError {
      // The host ProviderScope may be retired before a queued codec returns.
      return false;
    }
  }

  Future<void> _load() async {
    final revision = ++_revision;
    final owner = widget.owner;
    if (!_owns(owner, revision)) return;
    ui.Image decoded;
    try {
      decoded = await decodeTemporaryAttachmentFrame(
        widget.bytes,
        maxEdge: widget.maxEdge,
        stillOwned: () => _owns(owner, revision),
      );
    } catch (_) {
      return;
    }
    if (!_owns(owner, revision)) {
      decoded.dispose();
      return;
    }
    setState(() => _image = decoded);
  }

  void _retire() {
    _revision++;
    _image?.dispose();
    _image = null;
  }

  @override
  void dispose() {
    _retire();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final owned =
        ref.watch(appProvider.select((s) => s.chatScope == widget.owner));
    if (!owned) {
      _retire();
      return widget.fallback;
    }
    final image = _image;
    return image == null
        ? widget.fallback
        : RawImage(image: image, fit: widget.fit);
  }
}
