import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/grassbag_theme.dart';

void main() {
  for (final brightness in Brightness.values) {
    testWidgets(
        'status area keeps real canvas and dissolves only chat ink ($brightness)',
        (tester) async {
      const width = 300, height = 480;
      const statusInset = 44.0;
      final boundary = GlobalKey();
      final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
      final busyForeground = brightness == Brightness.dark
          ? const Color(0xFFF3F1E3)
          : const Color(0xFF10223C);
      final samples = [0, 12, 26, 37, 52, 72, 86, 95, 96, 103, 430];
      final columns = [32, 137, 258];

      Future<List<List<int>>> frame(
          {required bool ink, required bool fade}) async {
        await tester.pumpWidget(Theme(
          data: tokens.toMaterialTheme(),
          child: MediaQuery(
            data: const MediaQueryData(size: Size(300, 480)),
            child: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: width.toDouble(),
                height: height.toDouble(),
                child: RepaintBoundary(
                  key: boundary,
                  child: Stack(
                    alignment: Alignment.topLeft,
                    fit: StackFit.expand,
                    children: [
                      const GrassBagCanvasBackground(),
                      if (ink) ColoredBox(color: busyForeground),
                      if (fade)
                        const Positioned(
                          top: 0,
                          left: 0,
                          right: 0,
                          child: GrassBagCanvasStatusDissolve(
                              statusInset: statusInset),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ));
        final render =
            tester.renderObject<RenderRepaintBoundary>(find.byKey(boundary));
        final rows = await tester.runAsync(() async {
          final image = await render.toImage(pixelRatio: 1);
          try {
            final data =
                (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
            return [
              for (final x in columns)
                [
                  for (final y in samples)
                    data.getUint32(4 * (y * width + x), Endian.big)
                ],
            ];
          } finally {
            image.dispose();
          }
        });
        return rows!;
      }

      final ambient = await frame(ink: false, fade: false);
      final quiet = await frame(ink: false, fade: true);
      final backgroundInk = await frame(ink: true, fade: false);
      final busy = await frame(ink: true, fade: true);
      double rgbDiff(int a, int b) =>
          [24, 16, 8]
              .map((shift) =>
                  (((a >> shift) & 255) - ((b >> shift) & 255)).abs())
              .fold(0, (a, b) => a + b) /
          3.0;
      for (var c = 0; c < columns.length; c++) {
        final unmasked = [
          for (var i = 0; i < samples.length; i++)
            rgbDiff(backgroundInk[c][i], ambient[c][i]),
        ];
        final visible = [
          for (var i = 0; i < samples.length; i++)
            rgbDiff(busy[c][i], ambient[c][i]) / unmasked[i],
        ];
        for (var i = 0; i < samples.length; i++) {
          expect(rgbDiff(quiet[c][i], ambient[c][i]), lessThanOrEqualTo(2),
              reason:
                  'empty chat must not acquire a tinted bar at ${columns[c]},${samples[i]}');
        }
        expect(visible[2], lessThan(0.025),
            reason: 'little ink under system glyphs');
        expect(visible[3], greaterThan(visible[2]));
        expect(visible[4], greaterThan(visible[3]));
        expect(visible[5], inInclusiveRange(0.5, 0.9),
            reason: 'actual chat still shows through the navigation zone');
        expect(visible[6], greaterThan(visible[5]));
        expect(busy[c][9], backgroundInk[c][9]);
        expect(busy[c][10], backgroundInk[c][10],
            reason: 'no wash at the composer');
      }
      expect(tester.binding.hasScheduledFrame, isFalse);
    });
  }
}
