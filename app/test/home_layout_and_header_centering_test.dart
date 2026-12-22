import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/shell/grassbag_shell.dart';

Widget _buildShellUnderTest({
  required ProviderContainer container,
  required Size size,
}) {
  return UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).toMaterialTheme(),
      home: MediaQuery(
        data: MediaQueryData(size: size),
        child: const GrassBagGlassTierScope(
          tier: GrassBagGlassTier.solid,
          child: GrassBagShell(),
        ),
      ),
    ),
  );
}

void main() {
  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
  });

  tearDown(() {
    GrassBagStorage.instance.resetCacheForTest();
  });

  group('Top header search removal & exact mathematical title centering', () {
    testWidgets(
      'Phone empty home & active chat remove top search button and center title pill to 0.0px',
      (tester) async {
        const phoneSize = Size(390, 844);
        await tester.binding.setSurfaceSize(phoneSize);
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final container = ProviderContainer();
        addTearDown(container.dispose);
        final ctrl = container.read(appProvider.notifier);

        await tester.pumpWidget(
          _buildShellUnderTest(container: container, size: phoneSize),
        );
        await tester.pumpAndSettle();
        ctrl.state = ctrl.state.copyWith(
          glassTier: GrassBagGlassTier.solid,
          connectionPhase: ConnectionPhase.connected,
          activeWorkspace: 'demo',
          turns: const [],
          clearActiveSession: true,
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 600));

        // 1. Top search button does not exist on home screen
        expect(find.byKey(const ValueKey('top-inchat-search-btn')), findsNothing);

        // 2. Host title pill is dead-centered on 390px phone (center.dx == 195.0)
        final homeTitlePill = find.descendant(
          of: find.byTooltip('点击管理主机 · 长按快速切换'),
          matching: find.byType(GrassBagGlassPillButton),
        );
        expect(homeTitlePill, findsOneWidget);
        final homePillRect = tester.getRect(homeTitlePill);
        expect(homePillRect.center.dx, closeTo(phoneSize.width / 2.0, 0.5));

        // 3. Switch to active conversation with a long title -> top search button STILL absent
        // and title pill stays dead-centered without colliding with left/right buttons!
        const longTitle = '一个非常长的深度代码重构与性能调优会话标题用于校验居中不偏移';
        ctrl.state = ctrl.state.copyWith(
          activeSessionId: 'sess-center-check',
          sessions: const [
            ChatSessionItem(
              id: 'sess-center-check',
              title: longTitle,
              group: '今天',
            ),
          ],
          turns: const [
            NormalizedTurn(
              turnId: 't-center-1',
              status: 'completed',
              userMessage: NormalizedUserMessage(id: 'u1', text: '检查标题栏居中'),
              assistantText: '标题胶囊已精确居中。',
            ),
          ],
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        expect(find.byKey(const ValueKey('top-inchat-search-btn')), findsNothing);

        final chatTitlePill = find
            .ancestor(
              of: find.text(longTitle),
              matching: find.byType(GrassBagGlassPillButton),
            )
            .first;
        final chatPillRect = tester.getRect(chatTitlePill);
        final leftBtnRect = tester.getRect(find.byKey(const ValueKey('top-left-false')));
        final rightBtnRect = tester.getRect(find.byKey(const ValueKey('top-right-false')));

        expect(chatPillRect.center.dx, closeTo(phoneSize.width / 2.0, 0.5));
        expect(chatPillRect.left, greaterThanOrEqualTo(leftBtnRect.right + 7.5));
        expect(chatPillRect.right, lessThanOrEqualTo(rightBtnRect.left - 7.5));
      },
    );

    testWidgets(
      'Tablet asymmetric chrome (2 left buttons vs 1 right button) still centers title pill to 0.0px',
      (tester) async {
        const tabletSize = Size(1024, 768);
        await tester.binding.setSurfaceSize(tabletSize);
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final container = ProviderContainer();
        addTearDown(container.dispose);
        final ctrl = container.read(appProvider.notifier);

        await tester.pumpWidget(
          _buildShellUnderTest(container: container, size: tabletSize),
        );
        ctrl.state = ctrl.state.copyWith(
          glassTier: GrassBagGlassTier.solid,
          connectionPhase: ConnectionPhase.connected,
          tabletSidebarOpen: false,
          tabletWorkbenchOpen: false,
          activeWorkspace: 'grassbag',
          activeSessionId: 'sess-tab-center',
          sessions: const [
            ChatSessionItem(
              id: 'sess-tab-center',
              title: '平板对称居中验证',
              group: '今天',
            ),
          ],
          turns: const [
            NormalizedTurn(
              turnId: 't-tab-1',
              status: 'completed',
              userMessage: NormalizedUserMessage(id: 'u1', text: '平板顶栏测试'),
              assistantText: '非对称左右按钮下标题依然严格居中。',
            ),
          ],
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        expect(find.byKey(const ValueKey('top-inchat-search-btn')), findsNothing);
        expect(find.byKey(const ValueKey('top-left-true')), findsOneWidget);
        expect(find.byKey(const ValueKey('top-left-tab-new-chat')), findsOneWidget);
        expect(find.byKey(const ValueKey('top-right-true')), findsOneWidget);

        final tabTitlePill = find
            .ancestor(
              of: find.text('平板对称居中验证'),
              matching: find.byType(GrassBagGlassPillButton),
            )
            .first;
        final tabPillRect = tester.getRect(tabTitlePill);
        expect(tabPillRect.center.dx, closeTo(tabletSize.width / 2.0, 0.5));
      },
    );
  });

  group('Upgraded home layout symmetry, single-line setup capsule & Bento cards', () {
    testWidgets(
      'Narrow 360dp phone keeps hero, workspace pill, single-line setup bar, 2x2 Bento grid, and tip capsule symmetrically centered without wrapping or overflow',
      (tester) async {
        const narrowPhone = Size(360, 800);
        await tester.binding.setSurfaceSize(narrowPhone);
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final container = ProviderContainer();
        addTearDown(container.dispose);
        final ctrl = container.read(appProvider.notifier);

        await tester.pumpWidget(
          _buildShellUnderTest(container: container, size: narrowPhone),
        );
        ctrl.state = ctrl.state.copyWith(
          glassTier: GrassBagGlassTier.solid,
          connectionPhase: ConnectionPhase.connected,
          activeWorkspace: 'demo',
          workspaces: const [
            WorkspaceItem(id: 'demo', name: 'demo', path: '/workspace/demo'),
          ],
          turns: const [],
          clearActiveSession: true,
          activeModelProvider: 'deepseek-official',
          activeModelId: 'deepseek-chat',
          modelName: 'DeepSeek Chat',
          modelShort: 'DeepSeek Chat',
          modelGroups: const [
            ModelCatalogGroup(
              id: 'deepseek-official',
              name: 'DeepSeek',
              routable: true,
              models: [
                ModelCatalogEntry(
                  id: 'deepseek-chat',
                  name: 'DeepSeek Chat',
                  providerId: 'deepseek-official',
                  providerName: 'DeepSeek',
                ),
              ],
            ),
          ],
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 600));
        expect(tester.takeException(), isNull);

        final midX = narrowPhone.width / 2.0;

        // 1. Hero poetic headline centered
        final heroHeadlineRect = tester.getRect(find.text('静候此刻，想从哪里开始？'));
        expect(heroHeadlineRect.center.dx, closeTo(midX, 1.0));

        // 2. Content-hugging Workspace crystal pill sits cleanly centered below hero
        final wsAnchor = find.byKey(const ValueKey('empty-workspace-anchor'));
        expect(wsAnchor, findsOneWidget);
        expect(find.descendant(of: wsAnchor, matching: find.text('demo')), findsOneWidget);
        final wsRect = tester.getRect(wsAnchor);
        expect(wsRect.center.dx, closeTo(midX, 1.0));
        expect(wsRect.width, lessThan(200.0));
        expect(wsRect.top, greaterThan(heroHeadlineRect.bottom));

        // 3. Unified Segmented Liquid Glass Capsule keeps Preset, Permission & Temporary Chat on ONE row below Workspace pill
        final presetRect = tester.getRect(find.byKey(const ValueKey('empty-chat-preset')));
        final permRect = tester.getRect(find.byKey(const ValueKey('empty-chat-permission')));
        final tempToggleRect =
            tester.getRect(find.byKey(const ValueKey('empty-temp-chat-toggle')));
        expect(presetRect.top, greaterThan(wsRect.bottom));
        expect((presetRect.center.dy - permRect.center.dy).abs(), lessThan(1.5));
        expect((permRect.center.dy - tempToggleRect.center.dy).abs(), lessThan(1.5));

        // 4. Zero suggestion cards and zero rotating tip bar
        expect(find.text('看看工作区'), findsNothing);
        expect(find.text('跑一遍测试'), findsNothing);
        expect(find.byTooltip('轻点切换使用提示'), findsNothing);

        // 5. Toggling Temporary Chat on narrow 360dp phone omits the middle exit/workspace capsule
        // and keeps the mist row aligned with zero overflow; tapping '临时聊天' again exits cleanly.
        await tester.tap(find.byKey(const ValueKey('empty-temp-chat-toggle')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(tester.takeException(), isNull);
        expect(find.text('片刻私语，阅后无痕'), findsOneWidget);
        expect(find.text('退出临时聊天'), findsNothing);
        expect(find.byKey(const ValueKey('empty-workspace-anchor')), findsNothing);

        final presetAfter = tester.getRect(find.byKey(const ValueKey('empty-chat-preset')));
        final tempAfter = tester.getRect(find.byKey(const ValueKey('empty-temp-chat-toggle')));
        expect((presetAfter.center.dy - tempAfter.center.dy).abs(), lessThan(1.5));

        await tester.tap(find.byKey(const ValueKey('empty-temp-chat-toggle')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(tester.takeException(), isNull);
        expect(find.text('静候此刻，想从哪里开始？'), findsOneWidget);
        expect(find.byKey(const ValueKey('empty-workspace-anchor')), findsOneWidget);

        // Drain auto-dismiss toast and temporary-chat cleanup timers cleanly
        await tester.pump(const Duration(seconds: 7));
        await tester.pump(const Duration(seconds: 6));
      },
    );
  });
}
