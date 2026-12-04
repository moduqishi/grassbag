import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/turn_process_widget.dart';

void main() {
  group('Chat scroll & streaming smoothness regressions', () {
    testWidgets(
      'Cross-mount LRU caches populate for Markdown blocks, inline spans, and code highlighting across turn scroll recycle',
      (tester) async {
        clearPreviewRenderCachesForTest();
        expect(debugMdBlockSplitCacheLength, 0);
        expect(debugMdInlineSpansCacheLength, 0);
        expect(debugCodeHighlightCacheLength, 0);

        final container = ProviderContainer();
        addTearDown(container.dispose);

        final turns = List<NormalizedTurn>.generate(14, (i) {
          return NormalizedTurn(
            turnId: 'turn-$i',
            status: 'completed',
            userMessage: NormalizedUserMessage(
              id: 'u-$i',
              text: '请解释一下模块 $i 的实现细节',
              createdAt: 1700000000000 + i * 1000,
            ),
            assistantText: '# 章节 $i\n\n'
                '这是第 **$i** 段说明文字，包含公式 \\(x^{2}+y_{i}\\) 与内联 `code_$i`。\n\n'
                '```dart\n'
                'int compute$i(int x) {\n'
                '  return x * ${i + 1};\n'
                '}\n'
                '```\n\n'
                '| 列A | 列B |\n'
                '|---|---|\n'
                '| val_$i | ok |\n',
            steps: [
              ReasoningStep(
                id: 'r-$i',
                text: '第一段分析 $i\n\n第二段结论 $i',
                collapsedPreview: '第一段分析 $i',
              ),
            ],
          );
        });

        final ctrl = ScrollController();
        addTearDown(ctrl.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).toMaterialTheme(),
              home: Scaffold(
                body: ListView.builder(
                  controller: ctrl,
                  cacheExtent: 550,
                  itemCount: turns.length,
                  itemBuilder: (_, idx) => TurnView(
                    key: ValueKey('scroll-turn-$idx'),
                    turn: turns[idx],
                    isLastTurn: idx == turns.length - 1,
                    onOpenTerminal: () {},
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(debugMdBlockSplitCacheLength, greaterThan(0));
        expect(debugMdInlineSpansCacheLength, greaterThan(0));
        expect(debugCodeHighlightCacheLength, greaterThan(0));

        // Scroll all the way down, then back up to recycle mounted turns smoothly.
        await tester.fling(find.byType(ListView), const Offset(0, -1600), 2200);
        await tester.pumpAndSettle();
        expect(ctrl.offset, greaterThan(400));

        await tester.fling(find.byType(ListView), const Offset(0, 1600), 2200);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Streaming Markdown code block keeps state intact across Token #1 -> Token #2 -> completion without remount flicker',
      (tester) async {
        final container = ProviderContainer();
        addTearDown(container.dispose);

        NormalizedTurn makeStreamingTurn(String text, {bool streaming = true}) => NormalizedTurn(
              turnId: 'stream-turn-1',
              status: streaming ? 'streaming' : 'completed',
              userMessage: const NormalizedUserMessage(id: 'u-stream', text: '写一段代码'),
              assistantText: text,
            );

        Widget buildTree(NormalizedTurn turn) => UncontrolledProviderScope(
              container: container,
              child: MaterialApp(
                theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
                home: Scaffold(
                  body: SingleChildScrollView(
                    child: TurnView(
                      key: const ValueKey('live-turn'),
                      turn: turn,
                      isLastTurn: true,
                      onOpenTerminal: () {},
                    ),
                  ),
                ),
              ),
            );

        await tester.pumpWidget(buildTree(makeStreamingTurn('```dart\nfinal a = 1;')));
        await tester.pump(const Duration(milliseconds: 40));

        await tester.pumpWidget(buildTree(makeStreamingTurn('```dart\nfinal a = 1;\nfinal b = 2;')));
        await tester.pump(const Duration(milliseconds: 60));

        await tester.pumpWidget(
          buildTree(makeStreamingTurn('```dart\nfinal a = 1;\nfinal b = 2;\n```', streaming: false)),
        );
        await tester.pumpAndSettle();

        expect(find.textContaining('final b = 2;', findRichText: true), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'GrassBagInteractiveHighlight defers animation build on immediate scroll drag and GrassBagShimmerText paints cleanly',
      (tester) async {
        var buildCount = 0;
        final scrollCtrl = ScrollController();
        addTearDown(scrollCtrl.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).toMaterialTheme(),
            home: Scaffold(
              body: Column(
                children: [
                  const Padding(
                    padding: EdgeInsets.all(8),
                    child: GrassBagShimmerText(
                      '正在思考中…',
                      style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
                    ),
                  ),
                  Expanded(
                    child: ListView.builder(
                      controller: scrollCtrl,
                      itemCount: 30,
                      itemBuilder: (_, idx) {
                        if (idx == 0) {
                          return GrassBagInteractiveHighlight(
                            child: Builder(
                              builder: (_) {
                                buildCount++;
                                return const SizedBox(
                                  height: 80,
                                  child: Center(child: Text('Row 0')),
                                );
                              },
                            ),
                          );
                        }
                        return SizedBox(height: 80, child: Center(child: Text('Row $idx')));
                      },
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 64));
        final buildsBeforeScroll = buildCount;

        // Touch down on Row 0 and immediately drag upward to scroll down -> must NOT sync-rebuild!
        final gesture = await tester.startGesture(tester.getCenter(find.text('Row 0')));
        await tester.pump(const Duration(milliseconds: 8));
        await gesture.moveBy(const Offset(0, -120));
        await tester.pump(const Duration(milliseconds: 16));
        await gesture.up();
        await tester.pump(const Duration(milliseconds: 100));

        expect(buildCount, buildsBeforeScroll);
        expect(scrollCtrl.offset, greaterThan(60));
        expect(tester.takeException(), isNull);
      },
    );

    test('GrassBagAppState zero-alloc pendingInboxCount matches failedJobs and active host outbox', () {
      const state = GrassBagAppState(
        activeHostId: 'host-a',
        jobs: [
          BackgroundJobRecord(
            id: 'j1',
            command: 'echo ok',
            cwd: '/tmp',
            status: 'running',
            startedAtLabel: 'now',
            outputLines: [],
          ),
          BackgroundJobRecord(
            id: 'j2',
            command: 'exit 1',
            cwd: '/tmp',
            status: 'failed',
            startedAtLabel: 'now',
            outputLines: [],
          ),
        ],
        pendingOutbox: [
          PendingOutboxItem(
            id: 'o1',
            hostId: 'host-a',
            sessionId: 's1',
            text: 'hi',
            status: 'unsent',
          ),
          PendingOutboxItem(
            id: 'o2',
            hostId: 'host-a',
            sessionId: 's1',
            text: 'sending',
            status: 'sending',
          ),
          PendingOutboxItem(
            id: 'o3',
            hostId: 'host-b',
            sessionId: 's2',
            text: 'other',
            status: 'unsent',
          ),
        ],
      );
      expect(state.failedJobsCount, 1);
      expect(state.unsentOutboxCountForActiveHost, 1);
      expect(state.pendingInboxCount, 2);
    });
  });
}
