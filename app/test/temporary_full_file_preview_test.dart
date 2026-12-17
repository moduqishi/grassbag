import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/file_preview_sheet.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:shared_preferences/shared_preferences.dart';

final _ordinaryPng = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAIAAAAmkwkpAAAAEElEQVR4nGP4z8AARwzEcQCukw/x0F8jngAAAABJRU5ErkJggg==');
final _oldPng = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAUAAAAFCAIAAAACDbGyAAAAEElEQVR4nGNg+M+AgijkAwDklRjoHIoGMgAAAABJRU5ErkJggg==');
final _newPng = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAYAAAAGCAIAAABvrngfAAAAEElEQVR4nGNgYPiPgWgqBADY+yPdhYFXrAAAAABJRU5ErkJggg==');

class _PreviewController extends GrassBagController {
  final reads = <(ChatSessionScope, String)>[];
  final responses = <String, Future<Uint8List?>>{};

  void showScope(String id, {required bool temporary}) {
    state = state.copyWith(
      activeSessionId: id,
      isTemporaryChat: temporary,
      sessionRenderGen: state.sessionRenderGen + 1,
    );
  }

  @override
  Future<Uint8List?> readWorkspaceFileBytes(String path) {
    final scope = state.chatScope;
    reads.add((scope, path));
    return responses[scope.session] ?? Future<Uint8List?>.value();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _PreviewController controller;
  late ProviderContainer container;
  late BuildContext launchContext;
  final cache = PaintingBinding.instance.imageCache;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagController.disableAutoAppUpdateCheck = true;
    controller = _PreviewController();
    container = ProviderContainer(
      overrides: [appProvider.overrideWith((_) => controller)],
    );
    addTearDown(container.dispose);
    container.read(appProvider);
    cache.clear();
    cache.clearLiveImages();
  });

  tearDown(() {
    GrassBagController.disableAutoAppUpdateCheck = false;
    cache.clear();
    cache.clearLiveImages();
  });

  Future<void> mount(WidgetTester tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          navigatorKey: grassBagNavigatorKey,
          theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light)
              .toMaterialTheme(),
          home: Scaffold(body: Builder(builder: (context) {
            launchContext = context;
            return const SizedBox.expand();
          })),
        ),
      ),
    );
  }

  Future<void> openFile(
    WidgetTester tester, {
    ChatSessionScope? owner,
    bool workspace = false,
  }) async {
    if (workspace) {
      showWorkspaceFilePreviewSheet(
        launchContext,
        path: 'result.png',
        temporaryOwner: owner,
      );
    } else {
      showDeliverableFilePreviewSheet(
        launchContext,
        name: 'result.png',
        path: 'result.png',
        temporaryOwner: owner,
      );
    }
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
  }

  int frames(WidgetTester tester, int size) => tester
      .widgetList<RawImage>(find.byType(RawImage))
      .where((widget) => widget.image?.width == size)
      .length;

  Future<void> waitFrame(WidgetTester tester, int size) async {
    for (var i = 0; i < 30 && frames(tester, size) == 0; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 12)),
      );
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(frames(tester, size), 1);
  }

  for (final platform in [TargetPlatform.linux, TargetPlatform.android]) {
    final variant = TargetPlatformVariant.only(platform);

    testWidgets(
        'unresolved private workspace reads abstain without disabling local preview',
        (tester) async {
      controller.showScope('pending-session-photo', temporary: true);
      final owner = container.read(appProvider).chatScope;
      await mount(tester);
      await openFile(tester, owner: owner, workspace: true);
      await tester.pumpAndSettle();
      expect(controller.reads, isEmpty);
      expect(find.text('暂无法读取该临时附件'), findsOneWidget);

      grassBagNavigatorKey.currentState!.pop();
      await tester.pumpAndSettle();
      showMemoryFilePreviewSheet(
        launchContext,
        name: 'local.png',
        bytes: _newPng,
        temporaryOwner: owner,
      );
      await tester.pump();
      await waitFrame(tester, 6);
      expect(controller.reads, isEmpty);
      expect(cache.statusForKey(MemoryImage(_newPng)).tracked, isFalse);
    }, variant: variant);

    testWidgets(
        'active private full-file preview leaves same-name ordinary cache alone',
        (tester) async {
      controller.responses['ordinary'] = Future.value(_ordinaryPng);
      controller.responses['private'] = Future.value(_newPng);
      controller.showScope('ordinary', temporary: false);
      await mount(tester);
      await openFile(tester);
      await waitFrame(tester, 4);
      final ordinaryKey = MemoryImage(_ordinaryPng);
      expect(cache.statusForKey(ordinaryKey).keepAlive, isTrue);
      grassBagNavigatorKey.currentState!.pop();
      await tester.pumpAndSettle();

      controller.showScope('private', temporary: true);
      final owner = container.read(appProvider).chatScope;
      // Common untagged generated launch on desktop; tagged workspace on Android.
      await openFile(
        tester,
        owner: platform == TargetPlatform.android ? owner : null,
        workspace: platform == TargetPlatform.android,
      );
      await waitFrame(tester, 6);
      expect(frames(tester, 4), 0);
      expect(find.byType(Image), findsNothing);
      expect(cache.statusForKey(MemoryImage(_newPng)).tracked, isFalse);
      expect(cache.statusForKey(ordinaryKey).keepAlive, isTrue);
      expect(controller.reads.map((r) => (r.$1.session, r.$2)), [
        ('ordinary', 'result.png'),
        ('private', 'result.png'),
      ]);
    }, variant: variant);

    testWidgets(
        'exit and reopen never reinsert a retired read or dismiss the new preview',
        (tester) async {
      final late = Completer<Uint8List?>();
      try {
        controller.responses['old'] = late.future;
        controller.responses['new'] = Future.value(_newPng);
        controller.showScope('old', temporary: true);
        await mount(tester);
        final oldScope = container.read(appProvider).chatScope;
        await openFile(tester);
        expect(controller.reads, [(oldScope, 'result.png')]);

        controller.exitTemporaryChat(silent: true);
        await tester.pump();
        expect(container.read(appProvider).isTemporaryChat, isFalse);
        expect(cache.statusForKey(MemoryImage(_oldPng)).tracked, isFalse);

        controller.showScope('new', temporary: true);
        final newScope = container.read(appProvider).chatScope;
        await openFile(tester, owner: newScope);
        await waitFrame(tester, 6);
        late.complete(_oldPng);
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();

        expect(controller.reads,
            [(oldScope, 'result.png'), (newScope, 'result.png')]);
        expect(frames(tester, 5), 0);
        expect(frames(tester, 6), 1);
        expect(cache.statusForKey(MemoryImage(_oldPng)).tracked, isFalse);
        expect(cache.statusForKey(MemoryImage(_newPng)).tracked, isFalse);
      } finally {
        if (!late.isCompleted) late.complete();
      }
    }, variant: variant);

    testWidgets(
        'a tagged workspace action from a closed private scope abstains',
        (tester) async {
      controller.showScope('old', temporary: true);
      await mount(tester);
      final oldScope = container.read(appProvider).chatScope;
      controller.exitTemporaryChat(silent: true);
      controller.showScope('ordinary', temporary: false);
      controller.responses['ordinary'] = Future.value(_ordinaryPng);
      await tester.pump();
      await openFile(tester, owner: oldScope, workspace: true);
      expect(controller.reads, isEmpty);
      expect(find.text('result.png'), findsNothing);
      expect(cache.statusForKey(MemoryImage(_ordinaryPng)).tracked, isFalse);
    }, variant: variant);
  }
}
