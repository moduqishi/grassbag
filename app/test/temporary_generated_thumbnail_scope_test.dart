import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/turn_process_widget.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _deliverable = {'name': 'result.png', 'path': 'result.png'};
const _turn =
    NormalizedTurn(turnId: 'synthetic-turn', deliverables: [_deliverable]);
const _empty =
    NormalizedTurn(turnId: 'synthetic-turn', assistantText: 'Working');
final _red = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAIAAAAmkwkpAAAAEElEQVR4nGP4z8AARwzEcQCukw/x0F8jngAAAABJRU5ErkJggg==');
final _blue = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAIAAAAmkwkpAAAAEElEQVR4nGNgYPiPhIjiAACOsw/xs6MvMwAAAABJRU5ErkJggg==');
final _green = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAIAAAAmkwkpAAAAD0lEQVR4nGNg+M+AQMRxAJ6jD/Flt2QIAAAAAElFTkSuQmCC');

class _ThumbnailController extends GrassBagController {
  final reads = <(ChatSessionScope, String, String)>[];
  Future<Uint8List?> Function(ChatSessionScope) response = (_) async => null;

  // Set a synthetic view scope without invoking exit's unrelated global cache clear.
  void showScope({
    required String session,
    required bool temporary,
    required int generation,
    String workspace = 'fixture-workspace',
  }) {
    state = state.copyWith(
      activeSessionId: session,
      activeWorkspace: workspace,
      isTemporaryChat: temporary,
      sessionRenderGen: generation,
    );
  }

  @override
  Future<Uint8List?> readWorkspaceFileBytes(String filePath) {
    final scope = state.chatScope;
    reads.add((scope, state.activeWorkspace, filePath));
    return response(scope);
  }
}

void main() {
  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagController.disableAutoAppUpdateCheck = true;
    clearTurnProcessCaches(retireAttachmentLoads: true);
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
  });

  tearDown(() {
    GrassBagController.disableAutoAppUpdateCheck = false;
    clearTurnProcessCaches(retireAttachmentLoads: true);
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
  });

  (_ThumbnailController, ProviderContainer) fixture() {
    final ctrl = _ThumbnailController();
    final container = ProviderContainer(
      overrides: [appProvider.overrideWith((_) => ctrl)],
    );
    addTearDown(container.dispose);
    container.read(appProvider);
    return (ctrl, container);
  }

  Future<void> mount(
    WidgetTester tester,
    ProviderContainer container,
    String viewKey, {
    NormalizedTurn turn = _turn,
  }) async {
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light)
            .toMaterialTheme(),
        home: Scaffold(
            body: SingleChildScrollView(
          child: TurnView(
              key: ValueKey(viewKey), turn: turn, onOpenTerminal: () {}),
        )),
      ),
    ));
    await tester.pump();
  }

  Iterable<RawImage> frames(WidgetTester tester) => tester
      .widgetList<RawImage>(find.byType(RawImage))
      .where((widget) => widget.image?.width == 4 && widget.image?.height == 4);

  Future<List<int>> pixel(WidgetTester tester) async {
    for (var i = 0; i < 60 && frames(tester).isEmpty; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 16));
    }
    final image = frames(tester).single.image!;
    final bytes = await tester
        .runAsync(() => image.toByteData(format: ui.ImageByteFormat.rawRgba));
    return bytes!.buffer.asUint8List(bytes.offsetInBytes, 4).toList();
  }

  testWidgets(
      'same-name generated thumbnail private and ordinary caches stay separate',
      (tester) async {
    final (ctrl, container) = fixture();
    ctrl.response = (scope) async => scope.temporary ? _blue : _red;
    ctrl.showScope(session: 'ordinary-image', temporary: false, generation: 1);
    await mount(tester, container, 'ordinary');
    expect(await pixel(tester), [255, 0, 0, 255]);
    final provider = tester.widget<Image>(find.byType(Image)).image;
    final imageKey = await provider.obtainKey(ImageConfiguration.empty);
    final cache = PaintingBinding.instance.imageCache;
    expect(cache.statusForKey(imageKey).keepAlive, isTrue);
    final sizeBefore = cache.currentSize;

    ctrl.showScope(session: 'ephem-image', temporary: true, generation: 2);
    await mount(tester, container, 'temporary');
    expect(await pixel(tester), [0, 0, 255, 255]);
    expect(find.byType(Image), findsNothing);
    expect(cache.currentSize, sizeBefore);
    expect(cache.statusForKey(imageKey).keepAlive, isTrue);

    ctrl.showScope(session: 'ordinary-image', temporary: false, generation: 1);
    await mount(tester, container, 'ordinary again');
    expect(await pixel(tester), [255, 0, 0, 255]);
    expect(ctrl.reads.map((r) => (r.$1.session, r.$3)).toList(),
        [('ordinary-image', 'result.png'), ('ephem-image', 'result.png')]);
  });

  testWidgets('ordinary same-name files remain separate across workspaces',
      (tester) async {
    final (ctrl, container) = fixture();
    ctrl.showScope(
      session: 'ordinary',
      temporary: false,
      generation: 9,
      workspace: 'one',
    );
    ctrl.response = (_) async => _red;
    await mount(tester, container, 'ordinary one');
    expect(await pixel(tester), [255, 0, 0, 255]);

    ctrl.showScope(
      session: 'ordinary',
      temporary: false,
      generation: 9,
      workspace: 'two',
    );
    ctrl.response = (_) async => _green;
    await mount(tester, container, 'ordinary two');
    expect(await pixel(tester), [0, 255, 0, 255]);

    ctrl.showScope(
      session: 'ordinary',
      temporary: false,
      generation: 9,
      workspace: 'one',
    );
    await mount(tester, container, 'ordinary one again');
    expect(await pixel(tester), [255, 0, 0, 255]);
    expect(ctrl.reads.map((r) => r.$2), ['one', 'two']);
  });

  for (final changed in ['session', 'generation', 'workspace']) {
    testWidgets('late generated thumbnail from a retired $changed is discarded',
        (tester) async {
      final (ctrl, container) = fixture();
      final delayed = Completer<Uint8List?>();
      ctrl.response = (_) => delayed.future;
      ctrl.showScope(session: 'ephem-old', temporary: true, generation: 3);
      await mount(tester, container, 'retained view');
      expect(ctrl.reads.length, 1);

      ctrl.showScope(
        session: changed == 'session' ? 'ephem-new' : 'ephem-old',
        temporary: true,
        generation: changed == 'generation' ? 4 : 3,
        workspace: changed == 'workspace'
            ? 'different-workspace'
            : 'fixture-workspace',
      );
      await tester.pump();
      delayed.complete(_blue);
      await tester.pumpAndSettle();
      expect(frames(tester), isEmpty);
      expect(find.byType(Image), findsNothing);
      expect(PaintingBinding.instance.imageCache.currentSize, 0);

      ctrl.response = (_) async => _green;
      await mount(tester, container, 'new view');
      expect(await pixel(tester), [0, 255, 0, 255]);
      expect(ctrl.reads.length, 2);
      expect(PaintingBinding.instance.imageCache.currentSize, 0);
    });
  }

  testWidgets(
      'old generated thumbnail first mounted after exit cannot adopt ordinary scope',
      (tester) async {
    final (ctrl, container) = fixture();
    ctrl.response = (_) async => _green;
    ctrl.showScope(session: 'ephem-old', temporary: true, generation: 5);
    await mount(tester, container, 'retained view', turn: _empty);
    expect(ctrl.reads, isEmpty);

    ctrl.showScope(session: 'ordinary-now', temporary: false, generation: 6);
    await mount(tester, container, 'retained view');
    expect(ctrl.reads, isEmpty);
    expect(frames(tester), isEmpty);
    await tester.tap(find.text('result.png'));
    await tester.pumpAndSettle();
    expect(ctrl.reads, isEmpty);
    expect(frames(tester), isEmpty);
  });

  testWidgets(
      'generated temporary image reads only after same-generation session promotion',
      (tester) async {
    final (ctrl, container) = fixture();
    ctrl.response = (_) async => _blue;
    ctrl.showScope(
        session: 'pending-session-promotion', temporary: true, generation: 7);
    await mount(tester, container, 'same turn');
    expect(ctrl.reads, isEmpty);

    ctrl.showScope(session: 'ephem-promoted', temporary: true, generation: 7);
    await tester.pump();
    expect(await pixel(tester), [0, 0, 255, 255]);
    expect(ctrl.reads.map((r) => r.$1.session), ['ephem-promoted']);
    expect(PaintingBinding.instance.imageCache.currentSize, 0);
  });
}
