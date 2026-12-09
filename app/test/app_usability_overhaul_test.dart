import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/features/jobs_page.dart';
import 'package:grassbag/ui/features/schedules_page.dart';
import 'package:grassbag/ui/features/subagents_page.dart';
import 'package:grassbag/ui/settings/permissions_center_page.dart';
import 'package:grassbag/ui/settings/settings_page.dart';
import 'package:grassbag/ui/terminal/terminal_page.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

Widget _wrapUsabilityApp(
  Widget home, {
  required ProviderContainer container,
  Brightness brightness = Brightness.dark,
}) {
  return UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      theme: GrassBagTokens.resolve(GrassBagAccent.teal, brightness).toMaterialTheme(),
      builder: (_, child) => GlassAccessibilityScope(
        child: GrassBagGlobalToastHost(child: child ?? const SizedBox.shrink()),
      ),
      home: home,
    ),
  );
}

Future<void> _drainAndDispose(WidgetTester tester, ProviderContainer container) async {
  await tester.pumpWidget(const SizedBox.shrink());
  container.dispose();
  await tester.pump(const Duration(seconds: 4));
}

void main() {
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    GrassBagController.disableAutoAppUpdateCheck = true;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
  });

  group('App-Wide Usability & Workflow Closed-Loop Regression Suite', () {
    testWidgets(
      'Cross-platform PermissionsCenterPage manages AI tool permission tiers with high-risk confirmation and revokes remembered command rules',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
        try {
          final container = ProviderContainer();
          final ctrl = container.read(appProvider.notifier);

          ctrl.state = ctrl.state.copyWith(
            glassTier: GrassBagGlassTier.frosted,
            activeSessionId: 'sess-perm-1',
            activePermissionId: 'standard',
            permissionTiers: const [
              PermissionTier(
                id: 'standard',
                name: '标准审批',
                desc: '写入文件或执行敏感命令前询问',
                isDefault: true,
              ),
              PermissionTier(
                id: 'full-access',
                name: '完全放行',
                desc: '自动执行所有文件修改与终端命令',
                risky: true,
              ),
            ],
            sessionAllowedCommandPrefixes: const {'git status', 'npm test'},
          );

          await tester.pumpWidget(
            _wrapUsabilityApp(const PermissionsCenterPage(), container: container),
          );
          await tester.pumpAndSettle();

          expect(find.textContaining('AI 工具与终端操作权限'), findsOneWidget);
          expect(find.text('git status'), findsOneWidget);
          expect(find.text('npm test'), findsOneWidget);

          // Tap single prefix pill to revoke 'git status'
          await tester.tap(find.text('git status'));
          await tester.pumpAndSettle();
          expect(container.read(appProvider).sessionAllowedCommandPrefixes, {'npm test'});

          // Tapping risky permission tier requires explicit confirmation first
          await tester.tap(find.text('完全放行'));
          await tester.pumpAndSettle();
          expect(find.textContaining('切换到「完全放行」高权限模式'), findsOneWidget);
          await tester.tap(find.text('取消'));
          await tester.pumpAndSettle();
          expect(container.read(appProvider).activePermissionId, 'standard');

          await _drainAndDispose(tester, container);
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );

    testWidgets(
      'SettingsPage Appearance exposes live chat/code font size controls and Hosts exposes 1-tap host switch pill',
      (tester) async {
        tester.view.physicalSize = const Size(960, 1080);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
        try {
          final container = ProviderContainer();
          final ctrl = container.read(appProvider.notifier);

          ctrl.state = ctrl.state.copyWith(
            glassTier: GrassBagGlassTier.frosted,
            activeHostId: 'local',
            connectionPhase: ConnectionPhase.connected,
            hosts: [
              for (final h in ctrl.state.hosts)
                h.isLocal ? h.copyWith(online: true, bridged: true) : h,
              const ManagedHost(
                id: 'remote-dev',
                name: '工作室主机',
                address: 'http://192.168.1.88:3085',
                isLocal: false,
                online: true,
                bridged: true,
                latency: '12ms',
              ),
            ],
          );

          await tester.pumpWidget(
            _wrapUsabilityApp(
              SettingsPage(
                initialSection: SettingsSection.appearance,
                onOpenWebUi: () {},
              ),
              container: container,
            ),
          );
          await tester.pumpAndSettle();

          // Live font size controls in Appearance
          expect(find.text('对话正文字号'), findsOneWidget);
          expect(find.text('代码块与差异字号'), findsOneWidget);
          expect(container.read(appProvider).chatFontSize, 14);

          await tester.tap(find.text('A+').first);
          await tester.pumpAndSettle();
          expect(container.read(appProvider).chatFontSize, 15);
          expect(find.text('恢复默认字号'), findsOneWidget);

          await tester.tap(find.text('恢复默认字号'));
          await tester.pumpAndSettle();
          expect(container.read(appProvider).chatFontSize, 14);

          // Cross-platform Permissions section is visible in Settings nav list on macOS
          await tester.scrollUntilVisible(
            find.text('权限管理'),
            140,
            scrollable: find.byType(Scrollable).first,
          );
          expect(find.text('权限管理'), findsWidgets);

          // Open Hosts section and verify 1-tap '切换' button on non-active remote host row
          await tester.pumpWidget(
            _wrapUsabilityApp(
              SettingsPage(
                key: const ValueKey('settings-hosts'),
                initialSection: SettingsSection.hosts,
                onOpenWebUi: () {},
              ),
              container: container,
            ),
          );
          await tester.pumpAndSettle();
          expect(find.text('工作室主机'), findsOneWidget);
          expect(find.text('切换'), findsOneWidget);

          await _drainAndDispose(tester, container);
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );

    testWidgets(
      'SchedulesPage caps long prompts with expand toggle and Visual Schedule Builder synthesizes valid Cron expressions',
      (tester) async {
        tester.view.physicalSize = const Size(430, 932);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final container = ProviderContainer();
        final ctrl = container.read(appProvider.notifier);

        final longPrompt = List<String>.generate(6, (i) => '第 ${i + 1} 步巡检内容：检查模块状态与构建产物').join('\n');
        ctrl.state = ctrl.state.copyWith(
          glassTier: GrassBagGlassTier.frosted,
          connectionPhase: ConnectionPhase.connected,
          hosts: [
            for (final h in ctrl.state.hosts)
              h.isLocal ? h.copyWith(online: true, bridged: true) : h,
          ],
          schedules: [
            ScheduleTaskRecord(
              id: 'sched-1',
              name: '每日全量巡检',
              cronExpr: '0 9 * * *',
              humanSchedule: '每天 09:00',
              prompt: longPrompt,
              enabled: true,
              timezone: 'Asia/Shanghai',
            ),
          ],
        );

        await tester.pumpWidget(
          _wrapUsabilityApp(const SchedulesPage(), container: container),
        );
        await tester.pumpAndSettle();

        expect(find.text('展开完整指令'), findsOneWidget);
        await tester.tap(find.text('展开完整指令'));
        await tester.pumpAndSettle();
        expect(find.text('收起指令'), findsOneWidget);

        // Open Create Schedule sheet and verify visual modes + execution environment badge
        await tester.tap(find.byIcon(CupertinoIcons.add));
        await tester.pumpAndSettle();
        expect(find.textContaining('执行环境：'), findsOneWidget);
        expect(find.text('每天'), findsOneWidget);
        expect(find.text('每周'), findsOneWidget);
        expect(find.text('固定间隔'), findsOneWidget);
        expect(find.text('自定义 Cron'), findsOneWidget);

        // Switch to Weekly mode and bump time +1h -> 10:00 on weekdays (0 10 * * 1-5)
        await tester.tap(find.text('每周'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('+1h'));
        await tester.pumpAndSettle();
        expect(find.textContaining('Cron: 0 10 * * 1-5'), findsOneWidget);

        await _drainAndDispose(tester, container);
      },
    );

    testWidgets(
      'TerminalPage preserves open tabs across back navigation and toggles 2-row compact extra-keys dock on mobile',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final container = ProviderContainer();
        final ctrl = container.read(appProvider.notifier);
        ctrl.state = ctrl.state.copyWith(glassTier: GrassBagGlassTier.frosted);

        await tester.pumpWidget(
          _wrapUsabilityApp(
            Builder(
              builder: (ctx) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () => Navigator.of(ctx).push(
                      MaterialPageRoute<void>(builder: (_) => const TerminalPage()),
                    ),
                    child: const Text('打开终端'),
                  ),
                ),
              ),
            ),
            container: container,
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('打开终端'));
        await tester.pumpAndSettle();

        // Toggle 2-row extra-keys dock on 390dp viewport
        final toggleBtn = find.byKey(const ValueKey('term-toggle-two-row-keys'));
        expect(toggleBtn, findsOneWidget);
        await tester.tap(toggleBtn);
        await tester.pumpAndSettle();
        expect(find.text('粘贴'), findsOneWidget);
        expect(find.byKey(const ValueKey('term-extra-key-ctrl')), findsOneWidget);

        // Add a 2nd tab (#2), pop back to home, and re-open TerminalPage -> both tabs preserved!
        await tester.tap(find.byIcon(CupertinoIcons.add));
        await tester.pumpAndSettle();
        expect(find.textContaining('#2'), findsOneWidget);

        Navigator.of(tester.element(find.byType(TerminalPage))).pop();
        await tester.pumpAndSettle();
        expect(find.byType(TerminalPage), findsNothing);

        await tester.tap(find.text('打开终端'));
        await tester.pumpAndSettle();
        expect(find.textContaining('#2'), findsOneWidget);

        await _drainAndDispose(tester, container);
      },
    );

    testWidgets(
      'JobsPage prunes finished jobs in 1 tap and SubagentsPage prefills /teamwork prompt directly into composer',
      (tester) async {
        final container = ProviderContainer();
        final ctrl = container.read(appProvider.notifier);

        ctrl.state = ctrl.state.copyWith(
          glassTier: GrassBagGlassTier.frosted,
          connectionPhase: ConnectionPhase.connected,
          jobs: const [
            BackgroundJobRecord(
              id: 'job-run-1',
              command: 'npm run dev',
              status: 'running',
              cwd: '/workspace',
              startedAtLabel: '刚刚',
              outputLines: ['listening on :3000'],
            ),
            BackgroundJobRecord(
              id: 'job-done-1',
              command: 'flutter test',
              status: 'completed',
              cwd: '/workspace',
              startedAtLabel: '1 分钟前',
              outputLines: ['All tests passed!'],
            ),
          ],
        );

        await tester.pumpWidget(
          _wrapUsabilityApp(const JobsPage(), container: container),
        );
        await tester.pumpAndSettle();

        expect(find.text('清理已结束'), findsOneWidget);
        expect(find.text('重新运行'), findsOneWidget);
        await tester.tap(find.text('清理已结束'));
        await tester.pumpAndSettle();
        expect(container.read(appProvider).jobs.map((j) => j.id).toList(), ['job-run-1']);

        // SubagentsPage empty state prefills /teamwork prompt directly
        await tester.pumpWidget(
          _wrapUsabilityApp(const SubagentsPage(), container: container),
        );
        await tester.pumpAndSettle();
        expect(find.text('去对话试试多代理协作'), findsOneWidget);
        final prevSignal = container.read(appProvider).draftHydratedSignal;
        await tester.tap(find.text('去对话试试多代理协作'));
        await tester.pumpAndSettle();
        expect(container.read(appProvider).draftHydratedSignal, greaterThan(prevSignal));
        expect(ctrl.getComposerDraftForActiveHost(), startsWith('/teamwork '));

        await _drainAndDispose(tester, container);
      },
    );
  });
}
