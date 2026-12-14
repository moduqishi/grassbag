import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/ui/chat/chat_message_viewport.dart';

void main() {
  testWidgets(
      'real content paints beneath chrome, bounded by the IME, without hidden taps',
      (tester) async {
    const viewportKey = ValueKey('viewport');
    final screenKey = GlobalKey();
    final keyboard = ValueNotifier(0.0);
    final physicalKeyboard = ValueNotifier(0.0);
    final composer = ValueNotifier(60.0);
    final immersive = ValueNotifier(true);
    addTearDown(keyboard.dispose);
    addTearDown(physicalKeyboard.dispose);
    addTearDown(composer.dispose);
    addTearDown(immersive.dispose);
    var taps = 0;
    await tester.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: Align(
        alignment: Alignment.topLeft,
        child: SizedBox(
          width: 100,
          height: 240,
          child: RepaintBoundary(
            key: screenKey,
            child: ValueListenableBuilder<bool>(
              valueListenable: immersive,
              builder: (_, full, child) => ChatMessageViewport(
                key: viewportKey,
                bounds: ChatViewportBounds(
                  readingTop: 54,
                  restingComposerBottom: 24,
                  composerHeight: composer,
                  keyboardInset: keyboard,
                  physicalKeyboardInset: physicalKeyboard,
                  fallbackInset: 0,
                  immersive: full,
                ),
                child: child,
              ),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => taps++,
                child: const ColoredBox(color: Color(0xFFFE0A15)),
              ),
            ),
          ),
        ),
      ),
    ));
    final viewport =
        tester.renderObject<RenderClipRect>(find.byKey(viewportKey));
    final screen =
        tester.renderObject<RenderRepaintBoundary>(find.byKey(screenKey));

    Future<List<int>> sample(List<int> ys) async {
      final result = await tester.runAsync(() async {
        final image = await screen.toImage(pixelRatio: 1);
        try {
          final pixels =
              await image.toByteData(format: ui.ImageByteFormat.rawRgba);
          return [for (final y in ys) pixels!.getUint32(4 * (y * 100 + 50))];
        } finally {
          image.dispose();
        }
      });
      return result!;
    }

    const red = 0xfe0a15ff;
    expect(await sample([0, 30, 85, 189, 239]), [red, red, red, red, red]);
    expect(viewport.clipper!.getApproximateClipRect(viewport.size),
        const Rect.fromLTRB(0, 54, 100, 156));
    await tester.tapAt(const Offset(50, 20));
    await tester.tapAt(const Offset(50, 198));
    expect(taps, 0);
    await tester.tapAt(const Offset(50, 85));
    expect(taps, 1);

    keyboard.value = 76;
    physicalKeyboard.value = 76;
    await tester.pump();
    expect(tester.renderObject(find.byKey(viewportKey)), same(viewport));
    expect(
        await sample([30, 85, 120, 163, 164, 200]), [red, red, red, red, 0, 0]);
    expect(viewport.clipper!.getApproximateClipRect(viewport.size),
        const Rect.fromLTRB(0, 54, 100, 96));
    await tester.tapAt(const Offset(50, 120));
    expect(taps, 1,
        reason: 'the visible underlap is still not a message hit target');

    composer.value = 75;
    await tester.pump();
    expect(await sample([0, 100, 163, 164]), [red, red, red, 0],
        reason: 'height changes affect the reading window, not the paint edge');
    expect(viewport.clipper!.getApproximateClipRect(viewport.size).bottom, 81);

    physicalKeyboard.value = 0;
    await tester.pump();
    expect(await sample([30, 100, 239]), [red, red, red],
        reason:
            'snap-close exposes the screen before the dock finishes moving');
    expect(viewport.clipper!.getApproximateClipRect(viewport.size).bottom, 81);

    immersive.value = false;
    await tester.pump();
    expect(tester.renderObject(find.byKey(viewportKey)), same(viewport));
    expect(await sample([0, 60, 82, 120]), [0, red, 0, 0]);
    expect(tester.binding.hasScheduledFrame, false);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
