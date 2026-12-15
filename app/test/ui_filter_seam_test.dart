import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/services/app_update_service.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/drawer/sessions_drawer.dart';
import 'package:grassbag/ui/settings/app_update_sheet.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FixtureController extends GrassBagController {
  @override
  Future<List<AppUpdateMirrorProbeResult>> probeAppUpdateMirrors({
    bool force = false,
  }) async =>
      state.appUpdateMirrorResults;
}

Widget _app(ProviderContainer container, Brightness tone, Widget body) =>
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme:
            GrassBagTokens.resolve(GrassBagAccent.teal, tone).toMaterialTheme(),
        home: Scaffold(body: body),
      ),
    );

void _viewport(WidgetTester tester, Brightness tone) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize =
      tone == Brightness.light ? const Size(390, 844) : const Size(412, 915);
  addTearDown(tester.view.reset);
}

const _desk = ManagedHost(
  id: 'demo-host',
  name: '演示工作区',
  address: 'http://remote.example.test:3080',
  isLocal: false,
  online: true,
  bridged: true,
  dshVersion: '0.3.0',
  latency: '24 ms',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
  });
  tearDown(() {
    GrassBagController.disableAutoAppUpdateCheck = false;
  });

  for (final (width, scale) in [(304.0, 1.5), (252.0, 2.0)]) {
    testWidgets(
        'drawer keeps workspace and grouping usable at ${width}dp, ${scale}x type',
        (tester) async {
      _viewport(tester, Brightness.dark);
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final controller = _FixtureController();
      final container = ProviderContainer(
        overrides: [appProvider.overrideWith((_) => controller)],
      );
      addTearDown(container.dispose);
      controller.state = container.read(appProvider).copyWith(
            activeHostId: _desk.id,
            hosts: [_desk],
            connectionPhase: ConnectionPhase.connected,
            sessionGroupMode: SessionGroupMode.workspace,
            workspaces: const [
              WorkspaceItem(
                  id: 'ws-demo',
                  name: '自定义工作区',
                  path: '/work/demo',
                  explicit: true),
            ],
          );
      await tester.pumpWidget(_app(
        container,
        Brightness.dark,
        SizedBox(
          width: width,
          child: SessionsSidebar(
            isTabletDocked: false,
            onOpenTerminal: () {},
            onOpenFeatures: () {},
            onOpenSettings: () {},
            onOpenHostsSettings: () {},
          ),
        ),
      ));
      await tester.pumpAndSettle();
      final workspace = find.text('全部工作区');
      expect(workspace.hitTestable(), findsOneWidget);
      expect(tester.renderObject<RenderParagraph>(workspace).didExceedMaxLines,
          isFalse);
      final group = find.byTooltip('当前按目录分组，点击切换按时间');
      final select = find.byTooltip('批量多选');
      for (final f in [group, select]) {
        expect(tester.getSize(f).width, greaterThanOrEqualTo(48));
        expect(tester.getSize(f).height, greaterThanOrEqualTo(48));
      }
      if (scale == 1.5) {
        expect(find.text('按目录').hitTestable(), findsOneWidget);
      }
      await tester.tap(group);
      await tester.pumpAndSettle();
      expect(controller.state.sessionGroupMode, SessionGroupMode.date);
      expect(find.byTooltip('当前按时间分组，点击切换按目录'), findsOneWidget);
      await tester.tap(select);
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('退出多选'));
      await tester.pumpAndSettle();
      controller.setSidebarWorkspaceFilter('ws-demo');
      await tester.pumpAndSettle();
      expect(find.text('自定义工作区'), findsOneWidget);
      await tester.tap(find.byTooltip('清除工作区筛选'));
      await tester.pumpAndSettle();
      expect(controller.state.sidebarWorkspaceFilter, isNull);
      expect(workspace.hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 7));
    });
  }

  for (final tone in Brightness.values) {
    testWidgets(
        'history can scroll without a separator under the filters ($tone)',
        (tester) async {
      _viewport(tester, tone);
      final controller = _FixtureController();
      final container = ProviderContainer(
        overrides: [appProvider.overrideWith((_) => controller)],
      );
      addTearDown(container.dispose);
      controller.state = container.read(appProvider).copyWith(
            glassTier: GrassBagGlassTier.liquid,
            isDark: tone == Brightness.dark,
            activeHostId: _desk.id,
            hosts: [_desk],
            connectionPhase: ConnectionPhase.connected,
            sessionGroupMode: SessionGroupMode.workspace,
            workspaces: const [
              WorkspaceItem(
                  id: 'ws-demo',
                  name: '界面打磨',
                  path: '/work/demo',
                  explicit: true),
            ],
            sessions: [
              for (final (i, title) in const [
                '整理周末安排',
                '检查启动性能',
                '复核玻璃高光',
                '准备更新说明',
                '完善工作区布局',
                '比较截图细节',
                '调试手机连接',
                '看看新的设计',
                '验证本机引擎',
                '记录过渡动效',
                '整理交互反馈',
                '核对浅色模式',
                '优化消息输入',
                '调整日历样式',
                '修复状态栏留白',
                '检查对话权限',
              ].indexed)
                ChatSessionItem(
                  id: 'demo-$i',
                  title: title,
                  group: '今天',
                  workspaceId: 'ws-demo',
                  workspaceName: '界面打磨',
                  cwd: '/work/demo',
                ),
            ],
          );
      await tester.pumpWidget(_app(
        container,
        tone,
        Align(
          alignment: Alignment.centerLeft,
          child: SizedBox(
            width: 324,
            child: SessionsSidebar(
              isTabletDocked: false,
              onOpenTerminal: () {},
              onOpenFeatures: () {},
              onOpenSettings: () {},
              onOpenHostsSettings: () {},
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      final list = find.byKey(
          const PageStorageKey<String>('sessions-drawer-demo-host-workspace'));
      final scrollable =
          find.descendant(of: list, matching: find.byType(Scrollable));
      expect(find.text('全部工作区'), findsOneWidget);
      expect(find.text('按目录'), findsOneWidget);
      final pos = tester.state<ScrollableState>(scrollable.first).position;
      expect(pos.maxScrollExtent, greaterThan(80));
      await tester.drag(list, const Offset(0, -127));
      await tester.pumpAndSettle();
      expect(pos.pixels, greaterThan(18));
      expect(find.text('全部工作区').hitTestable(), findsOneWidget);
      expect(find.text('按目录').hitTestable(), findsOneWidget);
      // A painted sub-pixel strip is never needed between the pills and history,
      // even after enough scrolling to fully activate the old strip.
      final strip = find.descendant(
        of: find.byType(SessionsSidebar),
        matching: find.byWidgetPredicate((w) =>
            w is Container &&
            w.constraints?.minHeight == 0.6 &&
            w.color != null),
      );
      expect(strip, findsNothing);
      await tester.tap(find.text('按目录'));
      await tester.pumpAndSettle();
      expect(find.text('按时间'), findsOneWidget);
      expect(
          container.read(appProvider).sessionGroupMode, SessionGroupMode.date);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 7));
    });

    testWidgets('download routes have spacing instead of divider rules ($tone)',
        (tester) async {
      _viewport(tester, tone);
      final controller = _FixtureController();
      final container = ProviderContainer(
        overrides: [appProvider.overrideWith((_) => controller)],
      );
      addTearDown(container.dispose);
      controller.state = container.read(appProvider).copyWith(
        glassTier: GrassBagGlassTier.liquid,
        isDark: tone == Brightness.dark,
        appVersion: '1.4.0',
        appBuildNumber: 130,
        appUpdateInfo: const AppReleaseInfo(
          tagName: 'v1.4.1',
          versionName: '1.4.1',
          buildNumber: 131,
          title: 'GrassBag v1.4.1',
          body: '- 优化消息动画和等待状态\n- 改善本机引擎连接',
          htmlUrl: 'https://example.test/releases/v1.4.1',
          apkDownloadUrl: 'https://example.test/releases/grassbag.apk',
          apkSizeBytes: 45 * 1024 * 1024,
        ),
        appUpdateMirrorResults: [
          AppUpdateMirrorProbeResult(
            uri: Uri.parse('https://example.test/a'),
            label: '线路一',
            ok: true,
            bytesPerSecond: 3.2 * 1024 * 1024,
            latencyMs: 91,
          ),
          AppUpdateMirrorProbeResult(
            uri: Uri.parse('https://example.test/b'),
            label: '线路二',
            ok: false,
            error: '线路不可用，请稍后重试或切换线路',
          ),
          AppUpdateMirrorProbeResult(
            uri: Uri.parse('https://example.test/c'),
            label: '线路三',
            ok: true,
            bytesPerSecond: 1.8 * 1024 * 1024,
            latencyMs: 105,
          ),
          AppUpdateMirrorProbeResult(
            uri: Uri.parse('https://example.test/github'),
            label: 'GitHub 直连',
            ok: true,
            bytesPerSecond: 900 * 1024,
            latencyMs: 128,
          ),
        ],
      );
      await tester.pumpWidget(_app(
          container,
          tone,
          Consumer(
            builder: (context, ref, _) => Center(
              child: TextButton(
                onPressed: () => showAppUpdateSheet(context, ref),
                child: const Text('打开更新'),
              ),
            ),
          )));
      await tester.tap(find.text('打开更新'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('下载线路'));
      await tester.pumpAndSettle();
      expect(find.text('下载线路').hitTestable(), findsOneWidget);
      final section = find
          .ancestor(
            of: find.text('下载线路'),
            matching: find.byType(GrassBagSheetSection),
          )
          .first;
      expect(find.descendant(of: section, matching: find.byType(Divider)),
          findsNothing);
      expect(find.text('最快'), findsOneWidget);
      expect(find.text('线路不可用，请稍后重试或切换线路'), findsOneWidget);
      final routeScroll = find.descendant(
        of: section,
        matching: find.byWidgetPredicate((w) =>
            w is SingleChildScrollView && w.scrollDirection == Axis.horizontal),
      );
      expect(routeScroll, findsOneWidget);
      await tester.ensureVisible(find.text('线路二'));
      await tester.pumpAndSettle();
      expect(find.text('线路二').hitTestable(), findsOneWidget);
      await tester.tap(find.text('线路二'));
      await tester.pumpAndSettle();
      expect(container.read(appProvider).appUpdatePreferredMirrorUri, isNull);
      await tester.ensureVisible(find.text('GitHub 直连'));
      await tester.pumpAndSettle();
      expect(find.text('GitHub 直连').hitTestable(), findsOneWidget);
      await tester.tap(find.text('GitHub 直连'));
      await tester.pumpAndSettle();
      expect(find.text('手动指定'), findsOneWidget);
      expect(container.read(appProvider).appUpdatePreferredMirrorUri,
          'https://example.test/github');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 7));
    });
  }
}
