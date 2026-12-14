import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// The chat's readable/hit area is narrower than its painted backdrop.
/// In the immersive route, a single sliver still scrolls and paints behind
/// the floating controls. Content beneath them is not interactive.
class ChatViewportBounds extends CustomClipper<Rect> {
  ChatViewportBounds({
    required this.readingTop,
    required this.restingComposerBottom,
    required this.composerHeight,
    required this.keyboardInset,
    this.physicalKeyboardInset,
    required this.fallbackInset,
    required this.immersive,
  }) : super(
            reclip: Listenable.merge(
                [composerHeight, keyboardInset, physicalKeyboardInset]));

  final double readingTop;
  final double restingComposerBottom;
  final ValueListenable<double> composerHeight;
  final ValueListenable<double>? keyboardInset;
  final ValueListenable<double>? physicalKeyboardInset;
  final double fallbackInset;
  final bool immersive;

  double get _ime => keyboardInset?.value ?? fallbackInset;

  @override
  Rect getClip(Size size) {
    final y = readingTop.clamp(0.0, size.height);
    final bottom = math.max(restingComposerBottom, _ime + 8.0);
    final maxY =
        (size.height - bottom - composerHeight.value).clamp(y, size.height);
    return Rect.fromLTRB(0, y, size.width, maxY);
  }

  /// Draw under the status area and entire floating composer, stopping only
  /// where the actual IME begins. The sliver's head/tail spacers, not this
  /// rectangle, reserve room to bring the first/last content fully into view.
  Rect paintBounds(Size size) {
    if (!immersive) return getClip(size);
    final covered = physicalKeyboardInset?.value ?? _ime;
    return Rect.fromLTRB(
        0, 0, size.width, (size.height - covered).clamp(0.0, size.height));
  }

  @override
  Rect getApproximateClipRect(Size size) => getClip(size);

  @override
  bool shouldReclip(ChatViewportBounds old) =>
      old.readingTop != readingTop ||
      old.restingComposerBottom != restingComposerBottom ||
      old.composerHeight != composerHeight ||
      old.keyboardInset != keyboardInset ||
      old.physicalKeyboardInset != physicalKeyboardInset ||
      old.fallbackInset != fallbackInset ||
      old.immersive != immersive;
}

/// Uses the same one rectangular paint clip as a normal chat. Unlike an
/// opacity mask or a simulated backdrop, this adds no offscreen composition,
/// sampler, or ticker. The existing chrome sees the actual scrolled content.
class ChatMessageViewport extends ClipRect {
  const ChatMessageViewport({
    super.key,
    required ChatViewportBounds bounds,
    super.child,
  }) : super(clipper: bounds);

  @override
  RenderClipRect createRenderObject(BuildContext context) =>
      _RenderChatMessageViewport(clipper: clipper, clipBehavior: clipBehavior);
}

class _RenderChatMessageViewport extends RenderClipRect {
  _RenderChatMessageViewport(
      {required super.clipper, required super.clipBehavior});

  @override
  void paint(PaintingContext context, Offset offset) {
    final bounds = clipper;
    final messageLayer = child;
    if (bounds is! ChatViewportBounds ||
        !bounds.immersive ||
        messageLayer == null) {
      super.paint(context, offset);
      return;
    }
    // RenderClipRect's input/semantics still use getClip. Only the paint
    // rectangle is different, and it uses the same native IME signal.
    layer = context.pushClipRect(
      needsCompositing,
      offset,
      bounds.paintBounds(size),
      (context, offset) => context.paintChild(messageLayer, offset),
      clipBehavior: clipBehavior,
      oldLayer: layer as ClipRectLayer?,
    );
  }
}
