import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui_adapter/mini_app_io_io.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:shared_preferences/shared_preferences.dart';

GbMiniAppPackage _makePkg(
  String id, {
  String? name,
  String code = 'export default function App() { return null; }',
}) {
  return GbMiniAppPackage(
    id: id,
    name: name ?? id,
    runtimeKind: GbMiniAppRuntimeKind.scripting,
    initialPage: 'index',
    pages: const {},
    entryFile: 'index.tsx',
    files: <String, String>{'index.tsx': code},
  );
}

Widget _wrapTestApp(Widget child, {MediaQueryData? mediaQuery}) {
  Widget body = Scaffold(
    body: SingleChildScrollView(child: child),
  );
  if (mediaQuery != null) {
    body = MediaQuery(data: mediaQuery, child: body);
  }
  return ProviderScope(
    child: MaterialApp(
      theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
      home: body,
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GbMiniAppPermissionManager.instance.resetForTest();
  });

  // =========================================================================
  // 1. MINI-2: ScriptingParser recursion depth limit
  // =========================================================================
  group('MINI-2: ScriptingParser recursion depth limit', () {
    test('throws structured ScriptingSyntaxError instead of StackOverflowError on 200+ nested constructs', () {
      const depth = 220;

      final nestedParens = '${'(' * depth}1${')' * depth};';
      expect(
        () => ScriptingParser.parse(nestedParens),
        throwsA(isA<ScriptingSyntaxError>()),
      );

      final nestedJsx =
          'const v = ${'<VStack>' * depth}<Text>ok</Text>${'</VStack>' * depth};';
      expect(
        () => ScriptingParser.parse(nestedJsx),
        throwsA(isA<ScriptingSyntaxError>()),
      );

      final nestedObjects = 'const o = ${'{a:' * depth}1${'}' * depth};';
      expect(
        () => ScriptingParser.parse(nestedObjects),
        throwsA(isA<ScriptingSyntaxError>()),
      );

      final nestedArrays = 'const a = ${'[' * depth}1${']' * depth};';
      expect(
        () => ScriptingParser.parse(nestedArrays),
        throwsA(isA<ScriptingSyntaxError>()),
      );

      final nestedBlocks = '${'{' * depth}const x = 1;${'}' * depth}';
      expect(
        () => ScriptingParser.parse(nestedBlocks),
        throwsA(isA<ScriptingSyntaxError>()),
      );

      final nestedIfs = '${'if (a) ' * depth}b();';
      expect(
        () => ScriptingParser.parse(nestedIfs),
        throwsA(isA<ScriptingSyntaxError>()),
      );

      final nestedUnary = 'const u = ${'!' * depth}x;';
      expect(
        () => ScriptingParser.parse(nestedUnary),
        throwsA(isA<ScriptingSyntaxError>()),
      );

      final nestedExponent = 'const e = ${'2 ** ' * depth}2;';
      expect(
        () => ScriptingParser.parse(nestedExponent),
        throwsA(isA<ScriptingSyntaxError>()),
      );

      final nestedPattern = 'const ${'[' * depth}x${']' * depth} = v;';
      expect(
        () => ScriptingParser.parse(nestedPattern),
        throwsA(isA<ScriptingSyntaxError>()),
      );

      final nestedTemplateType = 'type T = ${'`\${' * depth}string${'}`' * depth}; const ok = 1;';
      expect(
        () => ScriptingParser.parse(nestedTemplateType),
        throwsA(isA<ScriptingSyntaxError>()),
      );
    });

    test('parses complex realistic TSX Mini-App without false positives', () {
      const complexTsx = '''
import { useState, useMemo } from "scripting"

type Item = { id: string; title: string; tags: string[] }

export default function App() {
  const [items, setItems] = useState<Item[]>([
    { id: "1", title: "Alpha", tags: ["core", "p1"] },
    { id: "2", title: "Beta", tags: ["ui"] },
  ])
  const [filter, setFilter] = useState("")

  const visible = useMemo(() => {
    return items
      .filter((it) => !filter || it.title.toLowerCase().includes(filter.toLowerCase()))
      .map((it) => ({
        ...it,
        badge: it.tags.length > 1 ? "multi" : "single",
      }))
  }, [items, filter])

  return (
    <NavigationStack>
      <List>
        <Section header={<Text>Workspace</Text>}>
          {visible.map((item) => (
            <HStack key={item.id}>
              <VStack>
                <Text>{item.title}</Text>
                <HStack>
                  {item.tags.map((tag) => (
                    <Text key={tag}>{`#\${tag}`}</Text>
                  ))}
                </HStack>
              </VStack>
              <Spacer />
              <Button title="Remove" action={() => {
                if (items.length > 0) {
                  setItems((prev) => prev.filter((p) => p.id !== item.id))
                }
              }} />
            </HStack>
          ))}
        </Section>
      </List>
    </NavigationStack>
  )
}
''';
      final program = ScriptingParser.parse(complexTsx);
      expect(program.body, isNotEmpty);
    });
  });

  // =========================================================================
  // 2. MINI-3 / MINI-4: GbMiniAppPermissionManager single-flight deduplication
  // =========================================================================
  group('MINI-3/4: GbMiniAppPermissionManager concurrency & single-flight', () {
    test('ensureLoaded deduplicates concurrent loads and does not clobber concurrent setGrant', () async {
      final mgr = GbMiniAppPermissionManager.instance;
      var loadCalls = 0;
      final gate = Completer<Map<String, Map<String, String>>>();
      mgr.loadAllOverrideForTest = () {
        loadCalls++;
        return gate.future;
      };

      final loadFutures = List<Future<void>>.generate(5, (_) => mgr.ensureLoaded());
      // Trigger a concurrent setGrant while initial ensureLoaded is still suspended.
      final grantFuture = mgr.setGrant('app_sf', GbMiniAppPermission.network, GbPermissionGrant.granted);

      await Future<void>.delayed(Duration.zero);
      expect(loadCalls, 1);

      gate.complete(<String, Map<String, String>>{
        'app_existing': <String, String>{'clipboard': 'granted'},
      });

      await Future.wait<void>([...loadFutures, grantFuture]);
      expect(loadCalls, 1);
      expect(mgr.grantState('app_existing', GbMiniAppPermission.clipboard), GbPermissionGrant.granted);
      expect(mgr.grantState('app_sf', GbMiniAppPermission.network), GbPermissionGrant.granted);
    });

    testWidgets('5 concurrent ensurePermission calls pop only 1 consent sheet and share its result', (tester) async {
      final mgr = GbMiniAppPermissionManager.instance;
      await tester.runAsync(() => mgr.ensureLoaded());
      late BuildContext hostCtx;
      await tester.pumpWidget(
        _wrapTestApp(
          Builder(
            builder: (ctx) {
              hostCtx = ctx;
              return const SizedBox(width: 100, height: 100);
            },
          ),
        ),
      );

      final futures = List<Future<bool>>.generate(
        5,
        (i) => mgr.ensurePermission(
          'app_concurrent',
          '并发测试小程序',
          GbMiniAppPermission.network,
          context: hostCtx,
          reason: '并发请求 #$i',
        ),
      );

      // Pump past the sheet entrance animation.
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      // Exactly ONE consent sheet should be open.
      expect(find.text('始终允许'), findsOneWidget);
      expect(mgr.inFlightPromptCount, 1);

      // Tap once -> resolves all 5 concurrent callers to `true` and dismisses the only sheet.
      await tester.tap(find.text('始终允许'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));

      expect(find.text('始终允许'), findsNothing);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
      final results = await Future.wait<bool>(futures);
      expect(results, equals(const <bool>[true, true, true, true, true]));
      expect(mgr.inFlightPromptCount, 0);
    });

    testWidgets('ensurePermission releases in-flight lock in finally when prompt throws', (tester) async {
      final mgr = GbMiniAppPermissionManager.instance;
      await tester.runAsync(() => mgr.ensureLoaded());
      late BuildContext hostCtx;
      await tester.pumpWidget(
        _wrapTestApp(
          Builder(
            builder: (ctx) {
              hostCtx = ctx;
              return const SizedBox(width: 100, height: 100);
            },
          ),
        ),
      );

      var promptCalls = 0;
      mgr.promptOverrideForTest = (appId, appName, perm, reason) async {
        promptCalls++;
        if (promptCalls == 1) {
          throw StateError('simulated sheet crash');
        }
        return 'once';
      };

      await expectLater(
        () => mgr.ensurePermission(
          'app_err',
          'ErrApp',
          GbMiniAppPermission.clipboard,
          context: hostCtx,
        ),
        throwsA(isA<StateError>()),
      );
      expect(mgr.inFlightPromptCount, 0);

      // Subsequent call must NOT deadlock and should prompt cleanly.
      final retryOk = await mgr.ensurePermission(
        'app_err',
        'ErrApp',
        GbMiniAppPermission.clipboard,
        context: hostCtx,
      );
      expect(retryOk, isTrue);
      expect(promptCalls, 2);
      expect(mgr.inFlightPromptCount, 0);
    });
  });

  // =========================================================================
  // 3. MINI-4: Notification.schedule timer tracking, cancel, cancelAll & dispose
  // =========================================================================
  group('MINI-4: Notification.schedule timer lifecycle & leak prevention', () {
    Future<void> grantNotifications(String appId) async {
      await GbMiniAppPermissionManager.instance.setGrant(
        appId,
        GbMiniAppPermission.notifications,
        GbPermissionGrant.granted,
      );
    }

    test('cancel(id) cancels pending Timer and prevents callback from firing', () async {
      const appId = 'notify_cancel_one';
      await grantNotifications(appId);
      final toasts = <String>[];
      final bridge = MiniAppHostBridge(
        package: _makePkg(appId),
        persistKv: false,
        onToast: (msg, _) => toasts.add(msg),
      );
      addTearDown(bridge.dispose);

      final engine = ScriptingEngine(
        files: bridge.package.files,
        entryFile: bridge.package.entryFile,
        hostBindingsBuilder: bridge.buildBindings,
      );
      addTearDown(engine.dispose);
      final bindings = bridge.buildBindings(engine);
      final notif = bindings['Notification']! as Map<String, Object?>;
      final scheduleFn = notif['schedule']! as ScriptingCallable;
      final cancelFn = notif['cancel']! as ScriptingCallable;

      final id = await scheduleFn.callAsync(const <Object?>[
        <String, Object?>{'id': 'n1', 'title': 'Reminder', 'body': 'Ping', 'delaySeconds': 0.08},
      ]);
      expect(id, 'n1');
      expect(bridge.scheduledNotificationCount, 1);

      await cancelFn.callAsync(const <Object?>['n1']);
      expect(bridge.scheduledNotificationCount, 0);

      await Future<void>.delayed(const Duration(milliseconds: 140));
      expect(toasts, isEmpty);
    });

    test('cancelAll() cancels all pending Timers and prevents any from firing', () async {
      const appId = 'notify_cancel_all';
      await grantNotifications(appId);
      final toasts = <String>[];
      final bridge = MiniAppHostBridge(
        package: _makePkg(appId),
        persistKv: false,
        onToast: (msg, _) => toasts.add(msg),
      );
      addTearDown(bridge.dispose);

      final engine = ScriptingEngine(
        files: bridge.package.files,
        entryFile: bridge.package.entryFile,
        hostBindingsBuilder: bridge.buildBindings,
      );
      addTearDown(engine.dispose);
      final notif = bridge.buildBindings(engine)['Notification']! as Map<String, Object?>;
      final scheduleFn = notif['schedule']! as ScriptingCallable;
      final cancelAllFn = notif['cancelAll']! as ScriptingCallable;

      await scheduleFn.callAsync(const <Object?>[
        <String, Object?>{'title': 'A', 'delaySeconds': 0.08},
      ]);
      await scheduleFn.callAsync(const <Object?>[
        <String, Object?>{'title': 'B', 'delaySeconds': 0.09},
      ]);
      expect(bridge.scheduledNotificationCount, 2);

      await cancelAllFn.callAsync(const <Object?>[]);
      expect(bridge.scheduledNotificationCount, 0);

      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(toasts, isEmpty);
    });

    test('dispose() clears all active notification Timers with zero post-dispose firing', () async {
      const appId = 'notify_dispose';
      await grantNotifications(appId);
      final toasts = <String>[];
      final bridge = MiniAppHostBridge(
        package: _makePkg(appId),
        persistKv: false,
        onToast: (msg, _) => toasts.add(msg),
      );
      final engine = ScriptingEngine(
        files: bridge.package.files,
        entryFile: bridge.package.entryFile,
        hostBindingsBuilder: bridge.buildBindings,
      );
      addTearDown(engine.dispose);
      final notif = bridge.buildBindings(engine)['Notification']! as Map<String, Object?>;
      final scheduleFn = notif['schedule']! as ScriptingCallable;

      await scheduleFn.callAsync(const <Object?>[
        <String, Object?>{'id': 'd1', 'title': 'AfterClose', 'delaySeconds': 0.06},
      ]);
      await scheduleFn.callAsync(const <Object?>[
        <String, Object?>{'id': 'd2', 'title': 'AfterClose2', 'delaySeconds': 0.08},
      ]);
      expect(bridge.scheduledNotificationCount, 2);

      bridge.dispose();
      expect(bridge.scheduledNotificationCount, 0);

      await Future<void>.delayed(const Duration(milliseconds: 140));
      expect(toasts, isEmpty);
    });
  });

  // =========================================================================
  // 4. MINI-5: Keychain hydration timeout & serialized write queue
  // =========================================================================
  group('MINI-5: Keychain hydration timeout & serialized write queue', () {
    test('defaultKeychainHydrateTimeout is >= 1500ms and tolerates slow Keystore cold wake-up', () async {
      expect(
        MiniAppHostBridge.defaultKeychainHydrateTimeout,
        greaterThanOrEqualTo(const Duration(milliseconds: 1500)),
      );

      const appId = 'kc_slow_hydrate';
      await GbMiniAppPermissionManager.instance.setGrant(
        appId,
        GbMiniAppPermission.keychain,
        GbPermissionGrant.granted,
      );
      final bridge = MiniAppHostBridge(
        package: _makePkg(appId, code: 'Keychain.get("token")'),
        persistKv: true,
      );
      addTearDown(bridge.dispose);

      bridge.keychainGetOverrideForTest = (key) async {
        // Previously 150ms would have timed out and wiped existing keys!
        await Future<void>.delayed(const Duration(milliseconds: 220));
        return jsonEncode(<String, String>{'token': 'persisted-secret'});
      };

      await bridge.hydrate();
      expect(bridge.keychainHydrateFailed, isFalse);

      final engine = ScriptingEngine(
        files: bridge.package.files,
        entryFile: bridge.package.entryFile,
        hostBindingsBuilder: bridge.buildBindings,
      );
      addTearDown(engine.dispose);
      final kc = bridge.buildBindings(engine)['Keychain']! as Map<String, Object?>;
      final getFn = kc['get']! as ScriptingCallable;
      expect(getFn.callSync(const <Object?>['token']), 'persisted-secret');
    });

    test('hydration timeout never overwrites remote Vault and recovers by merging once Vault wakes', () async {
      const appId = 'kc_timeout_guard';
      await GbMiniAppPermissionManager.instance.setGrant(
        appId,
        GbMiniAppPermission.keychain,
        GbPermissionGrant.granted,
      );
      final bridge = MiniAppHostBridge(
        package: _makePkg(appId, code: 'Keychain.set("k2", "v2")'),
        persistKv: true,
      );
      addTearDown(bridge.dispose);
      bridge.keychainHydrateTimeout = const Duration(milliseconds: 40);

      var remoteVault = jsonEncode(<String, String>{'k1': 'original-v1'});
      var vaultSlow = true;
      var putCount = 0;

      bridge.keychainGetOverrideForTest = (key) async {
        if (vaultSlow) {
          await Future<void>.delayed(const Duration(milliseconds: 160));
        }
        return remoteVault;
      };
      bridge.keychainPutOverrideForTest = (key, value) async {
        putCount++;
        remoteVault = value;
      };

      await bridge.hydrate();
      expect(bridge.keychainHydrateFailed, isTrue);

      final engine = ScriptingEngine(
        files: bridge.package.files,
        entryFile: bridge.package.entryFile,
        hostBindingsBuilder: bridge.buildBindings,
      );
      addTearDown(engine.dispose);
      final kc = bridge.buildBindings(engine)['Keychain']! as Map<String, Object?>;
      final setFn = kc['set']! as ScriptingCallable;

      // While Vault is still timing out, Keychain.set MUST NOT overwrite remote Vault!
      setFn.callSync(const <Object?>['k2', 'v2']);
      await bridge.flushKeychainForTest();
      expect(putCount, 0);
      expect(jsonDecode(remoteVault), equals(<String, String>{'k1': 'original-v1'}));

      // Once Vault recovers, next write merges remote k1 + pending k2 + new k3 without losing k1!
      vaultSlow = false;
      setFn.callSync(const <Object?>['k3', 'v3']);
      await bridge.flushKeychainForTest();
      expect(putCount, 1);
      expect(bridge.keychainHydrateFailed, isFalse);
      expect(
        jsonDecode(remoteVault),
        equals(<String, String>{'k1': 'original-v1', 'k2': 'v2', 'k3': 'v3'}),
      );
    });

    test('rapid concurrent Keychain set/remove calls serialize strictly with zero lost keys', () async {
      const appId = 'kc_serial_queue';
      await GbMiniAppPermissionManager.instance.setGrant(
        appId,
        GbMiniAppPermission.keychain,
        GbPermissionGrant.granted,
      );
      final bridge = MiniAppHostBridge(
        package: _makePkg(appId, code: 'Keychain.set("a", "1")'),
        persistKv: true,
      );
      addTearDown(bridge.dispose);

      var activeWrites = 0;
      var maxConcurrentWrites = 0;
      var writeSeq = 0;
      String? lastPersisted;

      bridge.keychainGetOverrideForTest = (_) async => null;
      bridge.keychainPutOverrideForTest = (key, value) async {
        final mySeq = ++writeSeq;
        activeWrites++;
        if (activeWrites > maxConcurrentWrites) maxConcurrentWrites = activeWrites;
        // Make earlier writes MUCH slower than later writes; without a serial queue
        // write #1 would finish last and clobber all later writes!
        final delayMs = mySeq == 1 ? 60 : (mySeq == 2 ? 30 : 2);
        await Future<void>.delayed(Duration(milliseconds: delayMs));
        lastPersisted = value;
        activeWrites--;
      };

      await bridge.hydrate();
      final engine = ScriptingEngine(
        files: bridge.package.files,
        entryFile: bridge.package.entryFile,
        hostBindingsBuilder: bridge.buildBindings,
      );
      addTearDown(engine.dispose);
      final kc = bridge.buildBindings(engine)['Keychain']! as Map<String, Object?>;
      final setFn = kc['set']! as ScriptingCallable;
      final removeFn = kc['remove']! as ScriptingCallable;

      setFn.callSync(const <Object?>['k1', 'v1']);
      setFn.callSync(const <Object?>['k2', 'v2']);
      setFn.callSync(const <Object?>['k3', 'v3']);
      removeFn.callSync(const <Object?>['k2']);
      setFn.callSync(const <Object?>['k4', 'v4']);

      await bridge.flushKeychainForTest();
      expect(maxConcurrentWrites, 1);
      expect(writeSeq, 5);
      expect(
        jsonDecode(lastPersisted!),
        equals(<String, String>{'k1': 'v1', 'k3': 'v3', 'k4': 'v4'}),
      );
    });
  });

  // =========================================================================
  // 5. WEB-2 & WEB-8: Pasteboard clipboard exception fallback & platform check
  // =========================================================================
  group('WEB-2 & WEB-8: Pasteboard clipboard fallback & platform reporting', () {
    test('Pasteboard.getString/setString/hasStrings degrade gracefully when clipboard throws PlatformException', () async {
      const appId = 'web_clipboard_denied';
      await GbMiniAppPermissionManager.instance.setGrant(
        appId,
        GbMiniAppPermission.clipboard,
        GbPermissionGrant.granted,
      );

      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.getData' || call.method == 'Clipboard.setData') {
          throw PlatformException(code: 'NotAllowedError', message: 'Browser denied clipboard access');
        }
        return null;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(SystemChannels.platform, null);
      });

      final toasts = <String>[];
      final bridge = MiniAppHostBridge(
        package: _makePkg(appId),
        persistKv: false,
        onToast: (msg, _) => toasts.add(msg),
      );
      addTearDown(bridge.dispose);

      final engine = ScriptingEngine(
        files: bridge.package.files,
        entryFile: bridge.package.entryFile,
        hostBindingsBuilder: bridge.buildBindings,
      );
      addTearDown(engine.dispose);
      final bindings = bridge.buildBindings(engine);
      final pb = bindings['Pasteboard']! as Map<String, Object?>;

      final got = await (pb['getString']! as ScriptingCallable).callAsync(const <Object?>[]);
      final setOk = await (pb['setString']! as ScriptingCallable).callAsync(const <Object?>['secret']);
      final hasAny = await (pb['hasStrings']! as ScriptingCallable).callAsync(const <Object?>[]);

      expect(got, '');
      expect(setOk, isFalse);
      expect(hasAny, isFalse);
      expect(toasts.length, 2);
    });
  });

  // =========================================================================
  // 6. MINI-5 / MINI-7: SSH bounded subprocess & ForEach / Image renderer guards
  // =========================================================================
  group('MINI-5/7: Bounded SSH subprocess & declarative ForEach/Image guards', () {
    test('miniAppRunBoundedProcess kills timed-out child with SIGKILL leaving zero orphan process', () async {
      if (!(Platform.isMacOS || Platform.isLinux)) return;

      final res = await miniAppRunBoundedProcess(
        '/bin/sh',
        const <String>['-c', r'echo $$; exec sleep 30'],
        timeout: const Duration(milliseconds: 220),
      );

      expect(res.ok, isFalse);
      expect(res.timedOut, isTrue);
      expect(res.exitCode, -1);
      expect(res.stderr, contains('超时'));

      final pidStr = res.stdout.trim();
      final pid = int.tryParse(pidStr);
      expect(pid, isNotNull);

      // Give kernel a brief moment to reap the SIGKILLed child, then assert PID is dead.
      await Future<void>.delayed(const Duration(milliseconds: 60));
      final probe = Process.runSync('kill', <String>['-0', '$pid']);
      expect(probe.exitCode, isNot(0), reason: 'Timed-out child PID $pid must not remain alive');
    });

    test('miniAppRunBoundedProcess enforces maxOutputBytes cap and kills flooding child', () async {
      if (!(Platform.isMacOS || Platform.isLinux)) return;

      const capBytes = 2048;
      final res = await miniAppRunBoundedProcess(
        '/bin/sh',
        const <String>['-c', 'yes AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'],
        timeout: const Duration(seconds: 5),
        maxOutputBytes: capBytes,
      );

      expect(res.ok, isFalse);
      expect(res.truncated, isTrue);
      expect(utf8.encode(res.stdout).length, lessThanOrEqualTo(capBytes));
      expect(res.stderr, contains('安全上限'));
    });

    testWidgets('GbUiNodeRenderer _buildForEach caps huge lists to prevent UI freeze and shows truncation notice',
        (tester) async {
      final hugeList = List<String>.generate(5000, (i) => 'row-item-$i');
      final node = <String, dynamic>{
        'type': 'for_each',
        'items': '{{state.rows}}',
        'template': <String, dynamic>{
          'type': 'text',
          'text': '{{item}}',
        },
      };

      await tester.pumpWidget(
        _wrapTestApp(
          GbUiNodeRenderer(
            node: node,
            tier: GrassBagGlassTier.liquid,
            onAction: (_) => null,
            exprContext: GbExpressionContext(state: <String, dynamic>{'rows': hugeList}),
          ),
        ),
      );

      expect(find.text('row-item-0'), findsOneWidget);
      expect(find.text('row-item-${GbUiNodeRenderer.maxForEachItems - 1}'), findsOneWidget);
      expect(find.text('row-item-${GbUiNodeRenderer.maxForEachItems}'), findsNothing);
      expect(find.text('row-item-4999'), findsNothing);
      expect(
        find.textContaining('仅展示前 ${GbUiNodeRenderer.maxForEachItems} 项（已省略 ${5000 - GbUiNodeRenderer.maxForEachItems} 项）'),
        findsOneWidget,
      );
    });

    testWidgets('GbUiNodeRenderer _buildImage blocks unsafe URLs and caps decode cacheWidth', (tester) async {
      // Unsafe URLs must render zero Image widgets.
      for (final badUrl in const <String>[
        'javascript:alert(1)',
        'file:///etc/passwd',
        'data:image/png;base64,iVBORw0KGgo=',
        'http://user:pass@example.com/pic.png',
      ]) {
        await tester.pumpWidget(
          _wrapTestApp(
            GbUiNodeRenderer(
              node: <String, dynamic>{'type': 'image', 'url': badUrl, 'width': 120, 'height': 80},
              tier: GrassBagGlassTier.liquid,
              onAction: (_) => null,
            ),
          ),
        );
        expect(find.byType(Image), findsNothing, reason: 'Blocked URL $badUrl must not mount Image');
      }

      // Valid HTTPS URL mounts Image wrapped in bounded ResizeImage.
      await tester.pumpWidget(
        _wrapTestApp(
          GbUiNodeRenderer(
            node: const <String, dynamic>{
              'type': 'image',
              'url': 'https://example.com/banner.png',
              'width': 5000,
              'height': 180,
            },
            tier: GrassBagGlassTier.liquid,
            onAction: (_) => null,
          ),
          mediaQuery: const MediaQueryData(size: Size(400, 800), devicePixelRatio: 3.0),
        ),
      );

      final imageWidget = tester.widget<Image>(find.byType(Image));
      expect(imageWidget.image, isA<ResizeImage>());
      final resized = imageWidget.image as ResizeImage;
      expect(resized.width, GbUiNodeRenderer.maxImageCacheDimensionPx);
    });
  });
}
