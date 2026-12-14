import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/main.dart' show GrassBagApp;
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _sid = 'route-motion-ordinary-chat';
const _id = 'route-motion-installed';
const _exitToast = '再按一次返回退出 GrassBag';
const _exitButton = '稍后关闭小程序';

const _package = GbMiniAppPackage(
  id: _id,
  name: '离线全屏测试',
  runtimeKind: GbMiniAppRuntimeKind.scripting,
  initialPage: 'main',
  pages: {},
  files: {
    'index.tsx': '''
import { Button, Script, Text, VStack } from "scripting";
export default function App() {
  return <VStack spacing={14}>
    <Text font="headline">Installed mini-app</Text>
    <Button title="稍后关闭小程序" action={() => {
      setTimeout(() => Script.exit(), 155);
    }} />
  </VStack>;
}
''',
  },
);

class _OrdinaryChat extends GrassBagController {
  _OrdinaryChat() {
    state = state.copyWith(
      onboardingCompleted: true,
      glassTier: GrassBagGlassTier.solid,
      nativeStatusHydrated: true,
      initialDomainsHydrated: true,
      connectionPhase: ConnectionPhase.connected,
      hosts: [state.localHost.copyWith(online: true, bridged: true)],
      activeSessionId: _sid,
      modelName: 'offline route fixture',
      sessions: const [
        ChatSessionItem(id: _sid, title: '离线长对话', group: '今天'),
      ],
      turns: [
        for (var i = 1; i <= 14; i++)
          NormalizedTurn(
            turnId: 'turn-$i',
            status: 'completed',
            userMessage: NormalizedUserMessage(id: 'user-$i', text: '记录 $i'),
            assistantText: '第 $i 条离线记录\n\n'
                '${'这是合成阅读场景，所有历史都归属于本机测试。\n\n' * 4}',
          ),
      ],
    );
  }

  @override
  Future<void> probeAndRefreshHost(String id) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final registry = GbMiniAppRegistry.instance;
  final storage = GrassBagStorage.instance;

  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
    storage.resetCacheForTest();
    registry.resetForTest();
    GbMiniAppSkillRegistry.instance.resetForTest();
    GbMiniAppPermissionManager.instance.resetForTest();
  });

  for (final (reduce, back) in [(false, true), (true, true), (false, false)]) {
    testWidgets(
      'only the installed runner can receive its delayed exit (reduce: $reduce, Back: $back)',
      (tester) async {
        tester.binding
            .handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(412, 915);
        tester.view.viewPadding = const FakeViewPadding(top: 26, bottom: 24);
        tester.platformDispatcher.accessibilityFeaturesTestValue =
            FakeAccessibilityFeatures(disableAnimations: reduce);
        addTearDown(tester.view.reset);
        addTearDown(
            tester.platformDispatcher.clearAccessibilityFeaturesTestValue);

        await registry.upsertCustomApp(_package);
        final pkg = registry.findById(_id)!;
        GrassBagController.preloadedInitialHostContexts = {
          'local': {
            'miniAppProjects': {
              _sid: {'id': _id, 'revision': pkg.updatedAtMs},
            },
          },
        };
        addTearDown(
            () => GrassBagController.preloadedInitialHostContexts = null);
        final ctrl = _OrdinaryChat();
        await tester.pumpWidget(ProviderScope(
          overrides: [appProvider.overrideWith((_) => ctrl)],
          child: const GrassBagApp(skipLaunchGate: true),
        ));

        Future<void> tick([int count = 8]) async {
          for (var i = 0; i < count; i++) {
            await tester.pump(const Duration(milliseconds: 40));
          }
        }

        try {
          await tick();
          expect(ctrl.chatProject, same(pkg));
          final chat =
              tester.element(find.byKey(const ValueKey('active-chat-stage')));
          final input = find.byType(EditableText).first;
          const draft = '尚未发送的普通草稿';
          await tester.enterText(input, draft);
          await tick();
          final timeline = find.byType(CustomScrollView).first;
          final position =
              tester.widget<CustomScrollView>(timeline).controller!.position;
          await tester.dragFrom(const Offset(200, 300), const Offset(0, 560));
          await tick();
          final reading = position.pixels;
          expect(position.extentAfter, greaterThan(240));

          final project = find.byKey(const ValueKey('chat-project-open'));
          await tester.tap(project.hitTestable());
          await tick(15);
          final runner = find.byType(GbMiniAppHostRunner);
          expect(runner, findsOneWidget);
          expect(tester.getSize(runner), const Size(412, 915));
          expect(find.text('Installed mini-app'), findsOneWidget);

          await tester.tap(find.text(_exitButton).hitTestable());
          await tester.pump(const Duration(milliseconds: 30));
          if (back) {
            await tester.binding.handlePopRoute();
            // Keep the outgoing route alive as its ordinary reverse
            // transition finishes, not a settled/pop-disposed caricature.
            await tester.pump(const Duration(milliseconds: 12));
            expect(runner, findsOneWidget);
          }
          await tester.pump(const Duration(milliseconds: 140));
          await tick(11);

          expect(runner, findsNothing);
          expect(find.text(_exitToast), findsNothing);
          expect(
              tester.element(find.byKey(const ValueKey('active-chat-stage'))),
              same(chat));
          expect(position.pixels, closeTo(reading, 1));
          expect(tester.widget<EditableText>(input).controller.text, draft);
          expect(tester.widget<EditableText>(input).focusNode.hasFocus, false);
          expect(ctrl.state.activeSessionId, _sid);
          expect(ctrl.state.pendingOutbox, isEmpty);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 20));
        }
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );
  }
}
