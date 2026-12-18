import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/turn_process_widget.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _ordinary =
    'iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAIAAAAmkwkpAAAAEElEQVR4nGP4z8AARwzEcQCukw/x0F8jngAAAABJRU5ErkJggg==';
const _private =
    'iVBORw0KGgoAAAANSUhEUgAAAAYAAAAGCAIAAABvrngfAAAAEElEQVR4nGNgYPiPgWgqBADY+yPdhYFXrAAAAABJRU5ErkJggg==';
const _label = '[图片: fixture]';

NormalizedTurn _inlineTurn(String image) => NormalizedTurn(
      turnId: 'fixture-$image',
      assistantText:
          'Inline preview ![fixture](data:image/png;base64,$image) after text.',
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final cache = PaintingBinding.instance.imageCache;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagController.disableAutoAppUpdateCheck = true;
    cache.clear();
    cache.clearLiveImages();
  });
  tearDown(() {
    GrassBagController.disableAutoAppUpdateCheck = false;
    debugResetRememberedImagePreviewSurface();
    cache.clear();
    cache.clearLiveImages();
  });

  Future<void> tapInlineImage(WidgetTester tester) async {
    final target = find.byWidgetPredicate(
      (widget) =>
          widget is RichText && widget.text.toPlainText().contains(_label),
    );
    expect(target, findsOneWidget);
    final paragraph = tester.renderObject<RenderParagraph>(target);
    final position = paragraph.text.toPlainText().indexOf(_label);
    final hitTarget = paragraph
        .getBoxesForSelection(
          TextSelection(baseOffset: position + 2, extentOffset: position + 5),
        )
        .first
        .toRect()
        .center;
    await tester.tapAt(paragraph.localToGlobal(hitTarget));

    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
  }

  int frames(WidgetTester tester, int width) => tester
      .widgetList<RawImage>(find.byType(RawImage))
      .where((img) => img.image?.width == width)
      .length;

  Future<void> waitFrame(WidgetTester tester, int width) async {
    for (var i = 0; i < 25 && frames(tester, width) == 0; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 12)),
      );
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(frames(tester, width), 1);
  }

  for (final platform in [TargetPlatform.linux, TargetPlatform.android]) {
    testWidgets(
        'inline source enters private lightbox without warming global cache',
        (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final controller = container.read(appProvider.notifier);
      final source = ValueNotifier<String>(_ordinary);
      addTearDown(source.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          navigatorKey: grassBagNavigatorKey,
          theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light)
              .toMaterialTheme(),
          home: Scaffold(
              body: SingleChildScrollView(
            child: ValueListenableBuilder<String>(
              valueListenable: source,
              builder: (_, image, __) => TurnView(
                key: ValueKey(image),
                turn: _inlineTurn(image),
                onOpenTerminal: () {},
              ),
            ),
          )),
        ),
      ));
      await tester.pump();

      await tapInlineImage(tester);
      await waitFrame(tester, 4);
      final provider = tester.widget<Image>(find.byType(Image)).image;
      final key = await provider.obtainKey(ImageConfiguration.empty);
      expect(cache.statusForKey(key).keepAlive, isTrue);
      expect(find.text('临时图片预览'), findsNothing);
      grassBagNavigatorKey.currentState!.pop();
      await tester.pumpAndSettle();
      final warmed = cache.currentSize;

      controller.startTemporaryChat(announce: false);
      source.value = _private;
      await tester.pump();
      await tapInlineImage(tester);
      await waitFrame(tester, 6);
      final privateWidgets = find.byType(Image).evaluate().length;
      debugPrint(
          'INLINE ${platform.name}: ordinary cache survives=${cache.statusForKey(key).keepAlive} '
          'private ImageProviders=$privateWidgets cache delta=${cache.currentSize - warmed}');
      expect(find.text('临时图片预览'), findsOneWidget);
      expect(privateWidgets, 0);
      expect(cache.currentSize, warmed);
      expect(cache.statusForKey(key).keepAlive, isTrue);

      controller.exitTemporaryChat(silent: true);
      await tester.pumpAndSettle();
      expect(find.text('临时图片预览'), findsNothing);
      expect(frames(tester, 6), 0);
    }, variant: TargetPlatformVariant.only(platform));
  }
}
