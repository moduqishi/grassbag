import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/common/pending_inbox_sheet.dart';
import 'package:grassbag/ui/detail/session_detail_page.dart';
import 'package:grassbag/ui/features/presets_manager_page.dart';
import 'package:grassbag/ui/sdui/schemastery_form.dart';
import 'package:grassbag/ui/settings/settings_page.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

Widget _wrapTestApp(Widget child, {required ProviderContainer container}) {
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);
  final darkTokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark);
  return UncontrolledProviderScope(
    container: container,
    child: GrassBagGlassTierScope(
      tier: GrassBagGlassTier.solid,
      child: LiquidGlassWidgets.wrap(
        brightnessResolver: Theme.maybeBrightnessOf,
        theme: GrassBagGlassConfig.themeDataFor(tokens, darkTokens, GrassBagGlassTier.solid),
        child: MaterialApp(
          theme: tokens.toMaterialTheme(),
          home: Scaffold(body: child),
        ),
      ),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagController.preloadedInitialPrefs = null;
  });

  group('App-Wide UX Overhaul', () {
    testWidgets('Sheet & confirm dialog interior padding taps never leak through to dismiss barrier, and monospace inputs disable smart quotes', (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);
      ctrl.state = container.read(appProvider).copyWith(glassTier: GrassBagGlassTier.solid);
      final textCtrl = TextEditingController();
      addTearDown(textCtrl.dispose);

      late BuildContext hostCtx;
      await tester.pumpWidget(
        _wrapTestApp(
          Builder(
            builder: (ctx) {
              hostCtx = ctx;
              return Padding(
                padding: const EdgeInsets.all(16),
                child: GrassBagTextField(
                  controller: textCtrl,
                  monospace: true,
                  placeholder: 'JSON input',
                ),
              );
            },
          ),
          container: container,
        ),
      );
      await tester.pumpAndSettle();

      // 1. Monospace GrassBagTextField disables autocorrect, smart quotes & smart dashes.
      final cupertinoField = tester.widget<CupertinoTextField>(find.byType(CupertinoTextField));
      expect(cupertinoField.autocorrect, isFalse);
      expect(cupertinoField.smartQuotesType, SmartQuotesType.disabled);
      expect(cupertinoField.smartDashesType, SmartDashesType.disabled);

      // 2. Confirm dialog interior padding tap does NOT accidentally close the dialog.
      bool? dialogRes;
      unawaited(
        showGrassBagConfirmDialog(
          hostCtx,
          title: '危险操作确认',
          message: '请确认后再继续。',
          confirmLabel: '确认',
          cancelLabel: '取消',
        ).then((v) => dialogRes = v),
      );
      await tester.pumpAndSettle();
      expect(find.text('危险操作确认'), findsOneWidget);
      final titleRect = tester.getRect(find.text('危险操作确认'));
      await tester.tapAt(Offset(titleRect.left - 10, titleRect.center.dy));
      await tester.pumpAndSettle();
      expect(find.text('危险操作确认'), findsOneWidget);
      expect(dialogRes, isNull);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(dialogRes, isFalse);

      // 3. Sheet interior blank space tap does NOT leak through to dismiss barrier.
      unawaited(
        showGrassBagSheet<void>(
          hostCtx,
          title: '测试弹窗',
          scrollableBody: false,
          shrinkWrapBody: true,
          bodyBuilder: (_) => const SizedBox(
            height: 160,
            child: Align(
              alignment: Alignment.topLeft,
              child: Text('内部标签'),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('测试弹窗'), findsOneWidget);
      final bodyRect = tester.getRect(find.text('内部标签'));
      // Tap empty area well inside the sheet body below the label.
      await tester.tapAt(Offset(bodyRect.center.dx, bodyRect.bottom + 80));
      await tester.pumpAndSettle();
      expect(find.text('测试弹窗'), findsOneWidget);
    });

    testWidgets('Pushed SettingsPage Appearance optical strength slider updates live, and onboarding preserves OS theme following', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);
      ctrl.state = container.read(appProvider).copyWith(
            glassTier: GrassBagGlassTier.liquid,
            glassOpticalStrength: 0.50,
            isDark: false,
          );

      // 1. Completing onboarding without manual theme toggle preserves OS brightness tracking.
      ctrl.completeOnboarding();
      ctrl.syncSystemBrightness(Brightness.dark);
      expect(container.read(appProvider).isDark, isTrue);
      ctrl.syncSystemBrightness(Brightness.light);
      expect(container.read(appProvider).isDark, isFalse);

      // Explicit setDark locks user choice and stops OS override.
      ctrl.setDark(true);
      ctrl.syncSystemBrightness(Brightness.light);
      expect(container.read(appProvider).isDark, isTrue);

      // 2. SettingsPage pushed onto Navigator rebuilds optical strength readout immediately!
      await tester.pumpWidget(
        _wrapTestApp(
          Builder(
            builder: (ctx) => TextButton(
              onPressed: () {
                Navigator.of(ctx).push(
                  MaterialPageRoute<void>(
                    builder: (_) => SettingsPage(
                      initialSection: SettingsSection.appearance,
                      onOpenWebUi: () {},
                    ),
                  ),
                );
              },
              child: const Text('打开外观设置'),
            ),
          ),
          container: container,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('打开外观设置'));
      await tester.pumpAndSettle();

      final sliderFinder = find.byKey(const ValueKey('glass-optical-strength-slider'));
      expect(sliderFinder, findsOneWidget);
      expect(find.text('恢复默认'), findsNothing);

      ctrl.setGlassOpticalStrength(0.82);
      await tester.pumpAndSettle();
      expect(find.text('82%'), findsOneWidget);
      expect(find.text('恢复默认'), findsOneWidget);
      // Drain the 180ms _persistPrefs debounce timer cleanly now that the header has zero jump animation.
      await tester.pump(const Duration(milliseconds: 220));
    });

    testWidgets('Pending Inbox rejects offline approval mutations safely, shows target path + Always Allow, and confirms draft removal', (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);

      const approval = PendingInteraction(
        id: 'inter-offline-1',
        kind: 'approval',
        sessionId: 'sess-1',
        payload: {
          'tool': 'write_file',
          'file_path': 'app/lib/main.dart',
          'reason': '更新入口主题同步',
        },
      );
      ctrl.state = container.read(appProvider).copyWith(
            glassTier: GrassBagGlassTier.solid,
            connectionPhase: ConnectionPhase.disconnected,
            sessions: const [ChatSessionItem(id: 'sess-1', title: '主题修复会话', group: '今天')],
            pendingInteractions: const [approval],
            pendingOutbox: [
              PendingOutboxItem(
                id: 'ob-confirm-1',
                hostId: 'local',
                sessionId: 'sess-1',
                text: '重要待发草稿内容',
                updatedAtMs: 1700000000000,
                status: 'queued_offline',
              ),
            ],
          );

      // Offline resolveInteractionById must return false (never fake green success).
      final ok = await ctrl.resolveInteractionById('inter-offline-1', 'allow');
      expect(ok, isFalse);

      late BuildContext hostCtx;
      await tester.pumpWidget(
        _wrapTestApp(
          Consumer(
            builder: (ctx, ref, _) {
              hostCtx = ctx;
              return TextButton(
                onPressed: () => showPendingInboxSheet(ctx, ref),
                child: const Text('打开收件箱'),
              );
            },
          ),
          container: container,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('打开收件箱'));
      await tester.pumpAndSettle();

      expect(hostCtx.mounted, isTrue);
      expect(find.text('当前主机尚未连接'), findsOneWidget);
      expect(find.textContaining('app/lib/main.dart'), findsOneWidget);
      expect(find.text('本对话始终允许'), findsOneWidget);

      // Tapping '移除' on unsent draft opens confirmation dialog instead of instant deletion.
      final removeBtn = find.text('移除');
      await tester.ensureVisible(removeBtn);
      await tester.pumpAndSettle();
      await tester.tap(removeBtn);
      await tester.pumpAndSettle();
      expect(find.text('移除这条未发送消息？'), findsOneWidget);
      expect(container.read(appProvider).unsentOutboxForActiveHost, hasLength(1));
    });

    testWidgets('SessionDetail uses exact relative Git diff matching and distinguishes Failed/Killed jobs from Completed', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);
      ctrl.state = container.read(appProvider).copyWith(
            glassTier: GrassBagGlassTier.solid,
            connectionPhase: ConnectionPhase.connected,
            hosts: [container.read(appProvider).localHost.copyWith(online: true, bridged: true)],
            activeSessionId: 'sess-wb-1',
            sessions: const [
              ChatSessionItem(id: 'sess-wb-1', title: '工作台测试', cwd: '/repo', group: '今天'),
            ],
            workspaceFiles: const [
              WorkspaceFileNode(name: 'pubspec.yaml', path: 'pubspec.yaml', isDir: false, subtitle: '1 KB'),
              WorkspaceFileNode(name: 'app_pubspec.yaml', path: 'app/pubspec.yaml', isDir: false, subtitle: '2 KB'),
            ],
            workspaceDiffs: const [
              WorkspaceDiffRecord(
                path: 'app/pubspec.yaml',
                added: 4,
                removed: 2,
                summary: '修改',
                unifiedDiff: '@@ -1,2 +1,4 @@\n-old\n+new',
              ),
            ],
            jobs: const [
              BackgroundJobRecord(
                id: 'job-fail',
                command: 'flutter test',
                cwd: '/repo',
                status: 'failed',
                startedAtLabel: '刚刚',
                outputLines: [],
              ),
              BackgroundJobRecord(
                id: 'job-kill',
                command: 'npm run dev',
                cwd: '/repo',
                status: 'killed',
                startedAtLabel: '1 分钟前',
                outputLines: [],
              ),
            ],
          );

      await tester.pumpWidget(
        _wrapTestApp(
          SessionDetailContent(
            isTabletPane: false,
            initialTab: 0,
            onOpenTerminal: () {},
            onOpenWebUi: () {},
            onOpenHostDetail: (_) {},
          ),
          container: container,
        ),
      );
      await tester.pumpAndSettle();

      // Exact matching: ONLY `app/pubspec.yaml` gets the `M +4 -2` badge, NOT root `pubspec.yaml`!
      expect(find.text('M +4 -2'), findsOneWidget);

      // Switch to Tab 2 ('终端') to verify Failed/Killed job statuses!
      await tester.tap(find.text('终端'));
      await tester.pumpAndSettle();
      expect(find.text('失败'), findsOneWidget);
      expect(find.text('已终止'), findsOneWidget);
      expect(find.text('完成'), findsNothing);
    });

    testWidgets('Presets import paste mode wraps cleanly at 360px and SchemasteryForm honors custom readOnlyMessage', (tester) async {
      tester.view.physicalSize = const Size(360, 760);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);
      ctrl.state = container.read(appProvider).copyWith(glassTier: GrassBagGlassTier.solid);

      await tester.pumpWidget(
        _wrapTestApp(
          Consumer(
            builder: (ctx, ref, _) => SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TextButton(
                    onPressed: () => showImportPresetSheet(ctx, ref),
                    child: const Text('打开导入预设'),
                  ),
                  SchemasteryForm(
                    schema: const {
                      'type': 'object',
                      'properties': {
                        'enabled': {'type': 'boolean', 'title': '启用'},
                      },
                    },
                    initialValues: const {'enabled': true},
                    tier: GrassBagGlassTier.solid,
                    readOnly: true,
                    readOnlyMessage: '当前主机未连接，恢复连接后即可修改保存。',
                    onSubmit: (_) async => null,
                  ),
                ],
              ),
            ),
          ),
          container: container,
        ),
      );
      await tester.pumpAndSettle();

      // 1. Custom offline read-only message displayed instead of misleading deployment read-only text.
      expect(find.text('当前主机未连接，恢复连接后即可修改保存。'), findsOneWidget);
      expect(find.text('当前部署将此配置设为只读，仅支持查看。'), findsNothing);

      // 2. Preset import sheet Paste mode renders zero overflow on 360px narrow phone!
      await tester.tap(find.text('打开导入预设'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('粘贴人设 / YAML'));
      await tester.pumpAndSettle();
      expect(find.text('人设 Markdown'), findsOneWidget);
      expect(find.text('DSH YAML'), findsOneWidget);
      expect(find.text('JSON'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
