import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui_adapter/flutter_impeller_backend.dart';
import 'package:grassbag/ui_adapter/mini_app_runtime.dart';
import 'package:grassbag/ui_adapter/mini_app_theme.dart';
import 'package:grassbag/ui_adapter/scripting_navigation_shell.dart';
import 'package:grassbag/ui_adapter/ui_backend.dart';

Widget _wrapSheetHost({
  required Widget child,
  bool disableAnimations = false,
}) {
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);
  final miniTheme = MiniAppThemeResolver.resolve(
    hostBrightness: Brightness.light,
    hostTokens: tokens,
    hostGlassTier: GrassBagGlassTier.liquid,
    reduceMotion: disableAnimations,
  );
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: tokens.toMaterialTheme(),
    home: Builder(
      builder: (ctx) {
        final mq = MediaQuery.of(ctx);
        return MediaQuery(
          data: mq.copyWith(disableAnimations: disableAnimations),
          child: GrassBagGlassTierScope(
            tier: GrassBagGlassTier.liquid,
            child: GrassBagUiAdapterScope(
              backend: FlutterImpellerUiBackend.instance,
              child: MiniAppThemeScope(
                theme: miniTheme,
                child: Scaffold(body: child),
              ),
            ),
          ),
        );
      },
    ),
  );
}

class _StatefulSheetBackgroundPage extends StatefulWidget {
  const _StatefulSheetBackgroundPage({
    required this.onInitState,
    required this.scrollController,
    required this.textController,
    required this.bounded,
  });

  final VoidCallback onInitState;
  final ScrollController scrollController;
  final TextEditingController textController;
  final bool bounded;

  @override
  State<_StatefulSheetBackgroundPage> createState() =>
      _StatefulSheetBackgroundPageState();
}

class _StatefulSheetBackgroundPageState
    extends State<_StatefulSheetBackgroundPage> {
  int _counter = 0;

  @override
  void initState() {
    super.initState();
    widget.onInitState();
  }

  @override
  Widget build(BuildContext context) {
    final header = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            children: [
              Text('count=$_counter', key: const ValueKey('bg-counter-text')),
              const SizedBox(width: 12),
              ElevatedButton(
                key: const ValueKey('bg-inc-btn'),
                onPressed: () => setState(() => _counter++),
                child: const Text('加一'),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: TextField(
            key: const ValueKey('bg-text-field'),
            controller: widget.textController,
            decoration: const InputDecoration(hintText: '输入备注'),
          ),
        ),
      ],
    );

    if (!widget.bounded) {
      return header;
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        header,
        Expanded(
          child: ListView.builder(
            key: const ValueKey('bg-scroll-list'),
            controller: widget.scrollController,
            itemCount: 40,
            itemBuilder: (_, idx) => SizedBox(
              height: 56,
              child: Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Text('列表项 #$idx'),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('LayoutOverflowCapture static root dispatcher & out-of-order lifecycle', () {
    test('A attach -> B attach -> A detach -> B detach restores original FlutterError.onError cleanly', () {
      final savedOriginal = FlutterError.onError;
      addTearDown(() => FlutterError.onError = savedOriginal);

      final receivedByOriginal = <String>[];
      void originalHandler(FlutterErrorDetails details) {
        receivedByOriginal.add(details.exceptionAsString());
      }

      FlutterError.onError = originalHandler;

      final captureA = LayoutOverflowCapture(maxEntries: 20);
      final captureB = LayoutOverflowCapture(maxEntries: 20);

      captureA.attach();
      captureA.attach(); // idempotent
      captureB.attach();
      expect(captureA.isAttached, isTrue);
      expect(captureB.isAttached, isTrue);
      expect(LayoutOverflowCapture.activeCaptureCount, 2);

      // While both A and B are attached, both capture overflows and original still receives them.
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: FlutterError('A RenderFlex overflowed by 12.0 pixels on the right.'),
          library: 'rendering library',
        ),
      );
      expect(captureA.count, 1);
      expect(captureB.count, 1);
      expect(receivedByOriginal.length, 1);

      // Out-of-order detach: A detaches BEFORE B.
      captureA.detach();
      captureA.detach(); // idempotent
      expect(captureA.isAttached, isFalse);
      expect(captureB.isAttached, isTrue);
      expect(LayoutOverflowCapture.activeCaptureCount, 1);

      // Error after A detached: A must NOT receive it; B and original MUST receive it.
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: FlutterError('A RenderFlex overflowed by 24.0 pixels on the bottom.'),
          library: 'rendering library',
        ),
      );
      expect(captureA.count, 1);
      expect(captureB.count, 2);
      expect(receivedByOriginal.length, 2);

      // Now B detaches: active list reaches 0 and original handler is restored verbatim.
      captureB.detach();
      expect(captureB.isAttached, isFalse);
      expect(LayoutOverflowCapture.activeCaptureCount, 0);
      expect(identical(FlutterError.onError, originalHandler), isTrue);

      // Subsequent errors go directly to originalHandler with zero capture interference.
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: FlutterError('A RenderFlex overflowed by 36.0 pixels on the right.'),
          library: 'rendering library',
        ),
      );
      expect(captureA.count, 1);
      expect(captureB.count, 2);
      expect(receivedByOriginal.length, 3);
    });

    test('third-party takeover of FlutterError.onError never loops infinitely or leaks detached captures', () {
      final savedOriginal = FlutterError.onError;
      addTearDown(() => FlutterError.onError = savedOriginal);

      var originalCount = 0;
      void originalHandler(FlutterErrorDetails details) {
        originalCount++;
      }

      FlutterError.onError = originalHandler;

      final captureA = LayoutOverflowCapture();
      captureA.attach();

      // Third party wraps the current FlutterError.onError (which is our static dispatcher).
      final wrappedPrev = FlutterError.onError;
      var thirdPartyCount = 0;
      void thirdPartyHandler(FlutterErrorDetails details) {
        thirdPartyCount++;
        wrappedPrev?.call(details);
      }

      FlutterError.onError = thirdPartyHandler;

      // Detach A while thirdParty owns FlutterError.onError: must not overwrite thirdParty
      // and must drop A from active captures.
      captureA.detach();
      expect(LayoutOverflowCapture.activeCaptureCount, 0);
      expect(identical(FlutterError.onError, thirdPartyHandler), isTrue);

      FlutterError.reportError(
        FlutterErrorDetails(
          exception: FlutterError('A RenderFlex overflowed by 8.0 pixels on the right.'),
        ),
      );
      expect(captureA.count, 0);
      expect(thirdPartyCount, 1);
      expect(originalCount, 1);

      // Attaching a new capture C while thirdParty wraps the static dispatcher must NOT
      // cause infinite recursion when an error fires.
      final captureC = LayoutOverflowCapture();
      captureC.attach();
      expect(LayoutOverflowCapture.activeCaptureCount, 1);

      FlutterError.reportError(
        FlutterErrorDetails(
          exception: FlutterError('A RenderFlex overflowed by 16.0 pixels on the right.'),
        ),
      );
      expect(captureC.count, 1);
      expect(captureA.count, 0);
      expect(thirdPartyCount, 2);
      expect(originalCount, 2);

      // Detaching C restores thirdParty cleanly and subsequent errors still reach thirdParty + original.
      captureC.detach();
      expect(LayoutOverflowCapture.activeCaptureCount, 0);
      expect(identical(FlutterError.onError, thirdPartyHandler), isTrue);

      FlutterError.reportError(
        FlutterErrorDetails(
          exception: FlutterError('A RenderFlex overflowed by 4.0 pixels on the right.'),
        ),
      );
      expect(captureC.count, 1);
      expect(thirdPartyCount, 3);
      expect(originalCount, 3);
    });
  });

  group('ScriptingInteractiveSheet background State preservation', () {
    testWidgets(
      'preserves background initState count, counter, TextEditingController, and ScrollController offset across false -> true -> false',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        var initStateCount = 0;
        final scrollController = ScrollController();
        final textController = TextEditingController();
        addTearDown(scrollController.dispose);
        addTearDown(textController.dispose);

        bool presented = false;
        late StateSetter setHostState;

        await tester.pumpWidget(
          _wrapSheetHost(
            child: StatefulBuilder(
              builder: (ctx, setState) {
                setHostState = setState;
                return ScriptingInteractiveSheet(
                  isPresented: presented,
                  title: '状态保活验证',
                  detents: const [
                    ScriptingSheetDetent.medium,
                    ScriptingSheetDetent.large,
                  ],
                  initialDetent: ScriptingSheetDetent.medium,
                  onDismiss: () => setState(() => presented = false),
                  backgroundChild: _StatefulSheetBackgroundPage(
                    onInitState: () => initStateCount++,
                    scrollController: scrollController,
                    textController: textController,
                    bounded: true,
                  ),
                  sheetChild: const Text('弹层正文内容'),
                );
              },
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(initStateCount, 1);
        expect(find.text('弹层正文内容'), findsNothing);

        // Mutate internal counter, form text, and scroll offset before presenting sheet.
        await tester.tap(find.byKey(const ValueKey('bg-inc-btn')));
        await tester.tap(find.byKey(const ValueKey('bg-inc-btn')));
        await tester.enterText(
          find.byKey(const ValueKey('bg-text-field')),
          '草稿内容-R7A3',
        );
        scrollController.jumpTo(320.0);
        await tester.pumpAndSettle();

        expect(find.text('count=2'), findsOneWidget);
        expect(textController.text, '草稿内容-R7A3');
        final savedOffset = scrollController.offset;
        expect(savedOffset, closeTo(320.0, 0.5));

        // Transition: false -> true (present sheet)
        setHostState(() => presented = true);
        await tester.pumpAndSettle();

        expect(initStateCount, 1);
        expect(find.text('弹层正文内容'), findsOneWidget);
        final depthScaleOpen = tester.widget<AnimatedScale>(
          find.byKey(const ValueKey('scripting-interactive-sheet-depth-stage')),
        );
        expect(depthScaleOpen.scale, closeTo(0.95, 0.001));

        // Transition: true -> false (dismiss sheet)
        setHostState(() => presented = false);
        await tester.pumpAndSettle();

        expect(initStateCount, 1);
        expect(find.text('弹层正文内容'), findsNothing);
        expect(find.text('count=2'), findsOneWidget);
        expect(textController.text, '草稿内容-R7A3');
        expect(scrollController.offset, closeTo(savedOffset, 0.5));

        final depthScaleClosed = tester.widget<AnimatedScale>(
          find.byKey(const ValueKey('scripting-interactive-sheet-depth-stage')),
        );
        expect(depthScaleClosed.scale, closeTo(1.0, 0.001));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'preserves background State under reduceMotion and unbounded sheet layouts',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        var initStateCount = 0;
        final scrollController = ScrollController();
        final textController = TextEditingController();
        addTearDown(scrollController.dispose);
        addTearDown(textController.dispose);

        bool presented = false;
        late StateSetter setHostState;

        await tester.pumpWidget(
          _wrapSheetHost(
            disableAnimations: true,
            child: SingleChildScrollView(
              child: StatefulBuilder(
                builder: (ctx, setState) {
                  setHostState = setState;
                  return ScriptingInteractiveSheet(
                    isPresented: presented,
                    bounded: false,
                    title: '无界模式弹层',
                    onDismiss: () => setState(() => presented = false),
                    backgroundChild: _StatefulSheetBackgroundPage(
                      onInitState: () => initStateCount++,
                      scrollController: scrollController,
                      textController: textController,
                      bounded: false,
                    ),
                    sheetChild: const Text('无界弹层正文'),
                  );
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(initStateCount, 1);
        await tester.tap(find.byKey(const ValueKey('bg-inc-btn')));
        await tester.enterText(
          find.byKey(const ValueKey('bg-text-field')),
          'unbounded-keep',
        );
        await tester.pumpAndSettle();

        setHostState(() => presented = true);
        await tester.pumpAndSettle();
        expect(initStateCount, 1);
        expect(find.text('无界弹层正文'), findsOneWidget);

        setHostState(() => presented = false);
        await tester.pumpAndSettle();
        expect(initStateCount, 1);
        expect(find.text('count=1'), findsOneWidget);
        expect(textController.text, 'unbounded-keep');
        expect(tester.takeException(), isNull);
      },
    );
  });
}
