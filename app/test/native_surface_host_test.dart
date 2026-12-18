import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/settings/settings_page.dart';
import 'package:grassbag/ui/sdui/sdui_surface.dart';
import 'package:grassbag/ui/features/sdui_extensions_page.dart';
import 'package:grassbag/ui/sdui/schemastery_form.dart';
import 'package:grassbag/ui/settings/dsh_settings_sheets.dart';
import 'package:grassbag/ui/features/all_features_page.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';

// Exercise the real Flutter platform view service and per-view codec, not just
// the compiler. Only the OS half of the embedding is replaced here.
class _Runner {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final views = <int, MethodChannel>{};
  final frames = <Map>[];
  int disposals = 0;
  int probes = 0;
  bool reject = false;
  bool seeded = false;
  bool dropSeed = false;
  int confirmations = 0, applies = 0;
  int version = 1;
  void install() {
    messenger.setMockMethodCallHandler(const MethodChannel(gbSurfaceChannel),
        (call) async {
      probes++;
      expect(call.method, 'capabilities');
      return {
        'version': version,
        if (seeded) 'seedVersion': 1,
        if (seeded) 'chromeVersion': 1,
        'kinds': [for (final k in GbElement.values) k.name]
      };
    });
    messenger.setMockMethodCallHandler(SystemChannels.platform_views,
        (call) async {
      if (call.method == 'create') {
        final args = call.arguments as Map;
        expect(args['viewType'], gbSurfaceChannel);
        final id = args['id'] as int;
        final channel = MethodChannel('$gbSurfaceChannel/$id');
        views[id] = channel;
        if (seeded) {
          final initial = const StandardMessageCodec().decodeMessage(
              ByteData.sublistView(args['params'] as Uint8List)) as Map;
          if (!dropSeed) frames.add(initial);
        } else {
          expect(args['params'], isNull);
        }
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'dispose') {
            disposals++;
            return null;
          }
          if (call.method == 'confirm') {
            confirmations++;
            if (frames.isEmpty) return false;
            final frame = frames.last;
            expect(call.arguments,
                {'token': frame['token'], 'revision': frame['revision']});
            return true;
          }
          expect(call.method, 'apply');
          applies++;
          frames.add(call.arguments as Map);
          return !reject;
        });
      }
      return null;
    });
  }

  Future<bool> event(
      {required String id,
      required String event,
      Object? value,
      int seq = 1,
      int? revision}) async {
    final channel = views.values.last;
    final payload = channel.codec.encodeMethodCall(MethodCall('event', {
      'version': 1,
      'token': frames.last['token'],
      'revision': revision ?? frames.last['revision'],
      'seq': seq,
      'id': id,
      'event': event,
      'value': value,
    }));
    final completer = Completer<bool>();
    await messenger.handlePlatformMessage(channel.name, payload, (bytes) {
      completer.complete(
          bytes != null && channel.codec.decodeEnvelope(bytes) == true);
    });
    return completer.future;
  }

  void dispose() {
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, null);
    messenger.setMockMethodCallHandler(
        const MethodChannel(gbSurfaceChannel), null);
    for (final channel in views.values) {
      messenger.setMockMethodCallHandler(channel, null);
    }
  }
}

Widget _app(Widget child) => ProviderScope(
      overrides: [
        appProvider.overrideWith((ref) =>
            GrassBagController()..setGlassTier(GrassBagGlassTier.frosted))
      ],
      child: GrassBagUiAdapterScope(
        backend: FlutterImpellerUiBackend.instance,
        child: MaterialApp(
          theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark)
              .toMaterialTheme(),
          builder: (_, c) =>
              GbPageRoot(child: GrassBagGlobalToastHost(child: c!)),
          home: child,
        ),
      ),
    );

Iterable<Map> _nodes(Map root) sync* {
  yield root;
  for (final child in root['children'] as List) {
    yield* _nodes(child as Map);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Runner runner;
  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    GbMiniAppPermissionManager.instance.resetForTest();
    GrassBagAppleNativeUi.enabled.value = true;
    runner = _Runner()..install();
  });
  tearDown(() {
    runner.dispose();
    debugDefaultTargetPlatformOverride = null;
    GrassBagAppleNativeUi.enabled.value = true;
    GrassBagStorage.instance.resetCacheForTest();
  });

  testWidgets(
      'feature launcher preserves real terminal and detail callbacks without routing strings',
      (tester) async {
    var terminal = 0, detail = 0;
    await tester.pumpWidget(_app(AllFeaturesPage(
      onOpenTerminal: () => terminal++,
      onOpenSessionDetail: () => detail++,
      onOpenHosts: () {},
      onOpenPlugins: () {},
      onOpenPhoneControl: () {},
      onOpenWebUi: () {},
    )));
    await tester.pumpAndSettle();
    expect(runner.views, hasLength(1));
    final nodes = _nodes(runner.frames.last['tree'] as Map);
    expect(nodes.where((n) => n['kind'] == 'grid'), hasLength(3));
    expect(nodes.where((n) => n['kind'] == 'item'), hasLength(12));
    expect(
        await runner.event(id: 'features:terminal.fill', event: 'press'), true);
    expect(
        await runner.event(id: 'features:folder.fill', event: 'press', seq: 2),
        true);
    expect(await runner.event(id: 'features:unknown', event: 'press', seq: 3),
        false);
    expect((terminal, detail), (1, 1));
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  for (final platform in [TargetPlatform.iOS, TargetPlatform.macOS]) {
    testWidgets(
        '$platform receives a usable page at creation, confirms only the stamp, and updates in place',
        (tester) async {
      runner.seeded = true;
      await tester.pumpWidget(
          _app(GbMiniAppHostRunner(package: createBlankScriptingTemplate())));
      await tester.pumpAndSettle();
      expect(runner.views, hasLength(1));
      expect((runner.confirmations, runner.applies), (1, 0));
      final initial = runner.frames.single;
      expect(initial['style'].keys,
          containsAll(['ink', 'surface', 'secondary', 'solidSurface']));
      final toggle = _nodes(initial['tree'] as Map)
          .singleWhere((n) => n['kind'] == 'toggle');
      expect(
          await runner.event(
              id: toggle['id'] as String, event: 'change', value: false),
          isTrue);
      await tester.pumpAndSettle();
      expect(runner.frames.last['props'][toggle['id']]['value'], false);
      expect(runner.views, hasLength(1));
      expect((runner.confirmations, runner.applies), (1, 1));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(runner.disposals, 1);
    }, variant: TargetPlatformVariant.only(platform));

    testWidgets(
        '$platform mounts one page, dispatches back into real TSX hooks and drops stale messages',
        (tester) async {
      await tester.pumpWidget(
          _app(GbMiniAppHostRunner(package: createBlankScriptingTemplate())));
      await tester.pumpAndSettle();
      expect(runner.views, hasLength(1));
      expect(runner.frames, hasLength(1));
      expect(
          find.byType(platform == TargetPlatform.iOS ? UiKitView : AppKitView),
          findsOneWidget);
      expect(find.byType(ScriptingVNodeRenderer), findsNothing);
      final snapshot = runner.frames.single;
      final nodes = _nodes(snapshot['tree'] as Map).toList();
      final toggle = nodes.singleWhere((n) => n['kind'] == 'toggle');
      final id = toggle['id'] as String;
      expect(await runner.event(id: id, event: 'change', value: false), isTrue);
      await tester.pumpAndSettle();
      expect(runner.views, hasLength(1));
      final delta = runner.frames.last;
      expect(delta['revision'], 2);
      expect(delta['tree'], isNull);
      expect(delta['props'][id]['value'], false);
      expect(jsonEncode(delta), contains('节能'));
      expect(
          await runner.event(
              id: id, event: 'change', value: true, seq: 2, revision: 1),
          isFalse);
      final wire = const StandardMessageCodec();
      expect(wire.encodeMessage(delta)!.lengthInBytes,
          lessThan(wire.encodeMessage(snapshot)!.lengthInBytes));
      final before = runner.frames.length;
      await tester.pump(const Duration(seconds: 5));
      expect(runner.frames.length, before);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(runner.disposals, 1);
      expect(await runner.event(id: id, event: 'change', value: true, seq: 3),
          isFalse);
    }, variant: TargetPlatformVariant.only(platform));
  }

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS, TargetPlatform.macOS]) {
    testWidgets('settings permission is complete and separate from title at 320: $platform', (tester) async {
      tester.view.physicalSize = const Size(320, 760);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      runner.seeded = true;
      await tester.pumpWidget(_app(SettingsPage(onOpenWebUi: () {})));
      await tester.pumpAndSettle();
      final c = ProviderScope.containerOf(tester.element(find.byType(SettingsPage))).read(appProvider.notifier);
      for (final level in kPermissionTiers) {
        c.state = c.state.copyWith(activePermissionId: level.id);
        await tester.pumpAndSettle();
        final summary = '标准模式 · ${level.name}';
        if (platform == TargetPlatform.android) {
          final line = find.text(summary);
          expect(line, findsOneWidget);
          expect(tester.getTopLeft(line).dy, greaterThanOrEqualTo(tester.getBottomLeft(find.text('通用与对话')).dy));
          expect(tester.widget<Text>(line).maxLines, isNull);
          expect(tester.widget<Text>(line).overflow, isNot(TextOverflow.ellipsis));
          expect(runner.views, isEmpty);
        } else {
          final initial = _nodes(runner.frames.first['tree'] as Map)
              .singleWhere((n) => (n['id'] as String).endsWith(':general'));
          final latest = runner.frames.last;
          final props = latest['tree'] == null
              ? latest['props'][initial['id']]
              : _nodes(latest['tree'] as Map).singleWhere((n) => n['id'] == initial['id'])['props'];
          expect(props['subtitle'], summary);
          expect(props['warn'], level.risky);
          expect(props['preview'], isNot(true));
        }
        expect(tester.takeException(), isNull);
      }
    }, variant: TargetPlatformVariant.only(platform));
  }

  testWidgets(
      'native header shares the settings host; back clears search, then pops',
      (tester) async {
    runner.seeded = true;
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_app(const SizedBox.shrink()));
    final nav = tester.state<NavigatorState>(find.byType(Navigator));
    unawaited(nav.push<void>(
        MaterialPageRoute(builder: (_) => SettingsPage(onOpenWebUi: () {}))));
    await tester.pumpAndSettle();
    final root = runner.frames.first['tree'] as Map;
    expect(root['props']['nativeBack'], true);
    final general = _nodes(root).singleWhere((n) => (n['id'] as String).endsWith(':general'));
    expect(general['props']['subtitle'], '标准模式 · 工作区内修改');
    expect(general['props']['preview'], isNot(true));
    expect(
        _nodes(root).where((n) =>
            n['props']['icon'] == 'desktopcomputer' &&
            n['kind'] == 'item' &&
            (n['id'] == 'settings:host' ||
                (n['id'] as String).endsWith(':hosts'))),
        hasLength(1));
    expect(find.byType(GrassBagUnifiedHeader), findsNothing);
    expect(
        await runner.event(id: 'settings:search', event: 'change', value: '主机'),
        true);
    await tester.pumpAndSettle();
    expect(jsonEncode(runner.frames.last), contains(':hosts'));
    expect(await runner.event(id: 'settings', event: 'press', seq: 2), true);
    await tester.pumpAndSettle();
    expect(nav.canPop(), isTrue);
    expect(runner.views, hasLength(1));
    expect(
        await runner.event(
            id: 'settings', event: 'press', value: 'forged route', seq: 3),
        false);
    expect(await runner.event(id: 'settings', event: 'press', seq: 4), true);
    await tester.pumpAndSettle();
    expect(nav.canPop(), isFalse);
    expect(runner.disposals, 1);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  for (final reject in [false, true]) {
    testWidgets(
        'missing seed: one full retry; fallback keeps navigation on rejection = $reject',
        (tester) async {
      runner.seeded = runner.dropSeed = true;
      runner.reject = reject;
      await tester.pumpWidget(_app(AllFeaturesPage(
        onOpenTerminal: () {},
        onOpenSessionDetail: () {},
        onOpenHosts: () {},
        onOpenPlugins: () {},
        onOpenPhoneControl: () {},
        onOpenWebUi: () {},
      )));
      await tester.pumpAndSettle();
      expect((runner.confirmations, runner.applies), (1, 1));
      final root = runner.frames.single['tree'] as Map;
      final rows = _nodes(root).where((n) => n['kind'] == 'item').toList();
      expect(rows.every((n) => n['props']['iconTint'] is int), true);
      expect(
          rows
              .where((n) => n['props']['badge'] == null)
              .any((n) => n['props']['warn'] == true),
          false);
      expect(root['props']['barTitle'], '全部功能');
      expect(find.byType(GrassBagUnifiedHeader),
          reject ? findsOneWidget : findsNothing);
      expect(find.byType(UiKitView), reject ? findsNothing : findsOneWidget);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  }

  testWidgets(
      'settings menu: live filtering, clear, route action and preference use the real app',
      (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_app(SettingsPage(onOpenWebUi: () {})));
    await tester.pumpAndSettle();
    expect(runner.views, hasLength(1));
    expect(
        await runner.event(id: 'settings:search', event: 'change', value: '深色'),
        true);
    await tester.pumpAndSettle();
    final results = _nodes(runner.frames.last['tree'] as Map)
        .where((n) => n['kind'] == 'item')
        .toList();
    expect(results, hasLength(1));
    expect(results.single['props']['title'], '外观与主题');
    expect(runner.views, hasLength(1));
    expect(
        await runner.event(
            id: results.single['id'] as String, event: 'press', seq: 2),
        true);
    await tester.pumpAndSettle();
    expect(find.text('外观与主题'), findsWidgets);
    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await tester.pumpAndSettle();
    expect(
        await runner.event(
            id: 'settings:search', event: 'change', value: '', seq: 3),
        true);
    await tester.pumpAndSettle();
    expect(jsonEncode(runner.frames.last), contains('DeepSeek 账号'));
    GrassBagAppleNativeUi.enabled.value = false;
    await tester.pumpAndSettle();
    expect(find.byType(UiKitView), findsNothing);
    expect(find.byKey(const ValueKey('settings-hero-account-row')),
        findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets(
      'Android reuses the same tree with GrassBag controls and never probes native Apple views',
      (tester) async {
    final pkg = createBlankScriptingTemplate().copyWith(files: {
      'index.tsx': '''
import { Navigation, VStack, Text, Button, useState } from "scripting";
function App() {
  const [counter,setCounter]=useState(1)
  return <VStack><Text>{String(counter)}</Text><Button title="增加" action={() => setCounter(counter+1)} /></VStack>
}
Navigation.present(<App />)
'''
    });
    await tester.pumpWidget(_app(GbMiniAppHostRunner(package: pkg)));
    await tester.pumpAndSettle();
    expect(find.byType(GbSurfaceHost), findsOneWidget);
    expect(find.byType(ScriptingVNodeRenderer), findsOneWidget);
    expect(runner.probes, 0);
    expect(runner.views, isEmpty);
    expect(find.text('1'), findsOneWidget);
    await tester.tap(find.text('增加'));
    await tester.pumpAndSettle();
    expect(find.text('2'), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets(
      'incompatible runner and rejected native frame preserve the whole Flutter page',
      (tester) async {
    runner.version = 2;
    await tester.pumpWidget(
        _app(GbMiniAppHostRunner(package: createBlankScriptingTemplate())));
    await tester.pumpAndSettle();
    expect(runner.views, isEmpty);
    expect(find.byType(ScriptingVNodeRenderer), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    runner.version = 1;
    runner.reject = true;
    await tester.pumpWidget(
        _app(GbMiniAppHostRunner(package: createBlankScriptingTemplate())));
    await tester.pumpAndSettle();
    expect(runner.disposals, 1);
    expect(find.byType(ScriptingVNodeRenderer), findsOneWidget);
    expect(find.byType(UiKitView), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  for (final section in [
    SettingsSection.general,
    SettingsSection.agentRuntime
  ]) {
    testWidgets('compact native settings detail owns exactly one bar: $section',
        (tester) async {
      runner.seeded = true;
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
          _app(SettingsPage(initialSection: section, onOpenWebUi: () {})));
      await tester.pumpAndSettle();
      final root = runner.frames.last['tree'] as Map;
      expect(root['props']['barTitle'], section.title);
      expect(root['props']['nativeBack'], true);
      expect(root['events'], contains('press'));
      expect(find.byType(GrassBagUnifiedHeader), findsNothing);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  }

  testWidgets('settings update the real controller; forged indexes rejected',
      (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_app(SettingsPage(
        initialSection: SettingsSection.general, onOpenWebUi: () {})));
    await tester.pumpAndSettle();
    expect(runner.views, hasLength(1));
    final ctrl = ProviderScope.containerOf(
            tester.element(find.byType(SettingsPage)),
            listen: false)
        .read(appProvider.notifier);
    final start = ctrl.state.enterToSend;
    expect(await runner.event(id: 'enter', event: 'change', value: !start),
        isTrue);
    await tester.pumpAndSettle();
    expect(ctrl.state.enterToSend, !start);
    expect(runner.frames.last['props']['enter']['value'], !start);
    expect(await runner.event(id: 'busy', event: 'change', value: 5, seq: 2),
        isFalse);
    expect(await runner.event(id: 'busy', event: 'change', value: 1, seq: 2),
        isTrue);
    await tester.pumpAndSettle();
    expect(ctrl.state.busyEnterMode, 'steer');
    expect(runner.views, hasLength(1));
    expect(jsonEncode(runner.frames.last), contains('步骤间隙立即插入指令'));
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('real namespace sheet opens read-only when offline',
      (tester) async {
    await tester.pumpWidget(_app(Consumer(
        builder: (ctx, ref, _) => TextButton(
            onPressed: () => showDshNamespaceEditorSheet(
                ctx,
                ref,
                const DshSettingsNamespace(
                    ns: 'ui-chat',
                    title: '对话',
                    group: 'UI',
                    subtitle: '设置',
                    schema: {
                      'type': 'object',
                      'properties': {
                        'enabled': {'type': 'boolean'}
                      }
                    },
                    value: {
                      'enabled': true
                    })),
            child: const Text('打开配置')))));
    await tester.pumpAndSettle();
    await tester.tap(find.text('打开配置'));
    await tester.pumpAndSettle();
    expect(runner.views, hasLength(1));
    final nodes = _nodes(runner.frames.single['tree'] as Map);
    expect(nodes.where((n) => n['id'] == 'save'), isEmpty);
    expect(
        nodes.singleWhere((n) => n['id'] == 'field:enabled')['props']
            ['disabled'],
        true);
    expect(
        await runner.event(id: 'field:enabled', event: 'change', value: false),
        isFalse);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets(
      'normalized DSH edits, numeric bounds, double-save and hidden values',
      (tester) async {
    final calls = <Map<String, dynamic>>[];
    final dirty = <bool>[];
    final done = Completer<String?>();
    await tester.pumpWidget(_app(SchemasteryForm(
        ownsViewport: true,
        tier: GrassBagGlassTier.frosted,
        schema: const {
          'uid': 1,
          'refs': {
            '1': {
              'type': 'object',
              'dict': {'preference': 2, 'fontSize': 3, 'name': 4, 'internal': 5}
            },
            '2': {
              'type': 'union',
              'list': [6, 7],
              'meta': {'default': 'dark'}
            },
            '3': {
              'type': 'number',
              'meta': {'step': 1, 'min': 10, 'max': 22, 'default': 14}
            },
            '4': {'type': 'string'},
            '5': {
              'type': 'string',
              'meta': {'hidden': true}
            },
            '6': {'type': 'const', 'value': 'light'},
            '7': {'type': 'const', 'value': 'dark'},
          }
        },
        initialValues: const {'name': '原始', 'internal': 'hidden-not-for-swift'},
        onDirtyChanged: dirty.add,
        onSubmit: (v) {
          calls.add(v);
          return done.future;
        })));
    await tester.pumpAndSettle();
    expect(runner.views, hasLength(1));
    expect(jsonEncode(runner.frames), isNot(contains('hidden-not-for-swift')));
    expect(
        await runner.event(id: 'field:preference', event: 'change', value: 0),
        true);
    await tester.pumpAndSettle();
    expect(
        await runner.event(
            id: 'field:fontSize', event: 'change', value: 15.5, seq: 2),
        false);
    expect(
        await runner.event(
            id: 'field:fontSize', event: 'change', value: 23, seq: 2),
        false);
    expect(
        await runner.event(
            id: 'field:fontSize', event: 'change', value: 16.0, seq: 2),
        true);
    await tester.pumpAndSettle();
    expect(
        await runner.event(
            id: 'field:name', event: 'change', value: '蛋糕', seq: 3),
        true);
    await tester.pumpAndSettle();
    expect(dirty, [true]);
    expect(await runner.event(id: 'save', event: 'press', seq: 4), true);
    await tester.pumpAndSettle();
    expect(await runner.event(id: 'save', event: 'press', seq: 5), false);
    expect(calls, [
      {
        'preference': 'light',
        'fontSize': 16,
        'name': '蛋糕',
        'internal': 'hidden-not-for-swift'
      }
    ]);
    expect(calls.single['fontSize'], isA<int>());
    done.complete(null);
    await tester.pumpAndSettle();
    expect(dirty, [true, false]);
    expect(runner.views, hasLength(1));
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets(
      'unsupported credentials and freeform values remain in original editor',
      (tester) async {
    for (final f in [
      {'type': 'string', 'role': 'credential-ref'},
      {'type': 'string', 'format': 'password'},
      {'type': 'string', 'secret': true},
      {'type': 'integer', 'minimum': 1},
      {
        'type': 'string',
        'enum': ['A', 'B'],
        'allowCustom': true
      },
    ]) {
      await tester.pumpWidget(_app(SchemasteryForm(
          ownsViewport: true,
          tier: GrassBagGlassTier.frosted,
          schema: {
            'type': 'object',
            'properties': {'field': f}
          },
          initialValues: const {},
          onSubmit: (_) async => null)));
      await tester.pumpAndSettle();
      expect(find.text('可视化配置'), findsOneWidget);
      expect(runner.frames, isEmpty);
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets(
      'declarative mini-app: a bound editor, condition, loop and button reach the live controller',
      (tester) async {
    const pkg = GbMiniAppPackage(
        id: 'dev.test.form',
        name: '表单',
        initialPage: 'root',
        initialState: {
          'name': '',
          'show': true,
          'mode': 'queue',
          'items': [
            {'id': 'tea', 'name': '茶'}
          ]
        },
        pages: {
          'root': GbMiniAppPageSpec(id: 'root', title: '测试页面', body: {
            'type': 'column',
            'children': [
              {'type': 'text_field', 'label': '名字', 'bind': 'name'},
              {'type': 'switch', 'label': '显示', 'bind': 'show'},
              {
                'type': 'segmented',
                'bind': 'mode',
                'options': [
                  {'label': '排队', 'value': 'queue'},
                  {'label': '插话', 'value': 'steer'}
                ]
              },
              {
                'type': 'if',
                'condition': '{{state.show}}',
                'then': {'type': 'text', 'value': '你好，{{state.name}}'}
              },
              {
                'type': 'for_each',
                'items': '{{state.items}}',
                'template': {
                  'type': 'button',
                  'label': '{{item.name}}',
                  'action': {
                    'type': 'set_state',
                    'target': 'chosen',
                    'value': '{{item.id}}'
                  }
                }
              },
            ]
          })
        });
    final ctrl = GbMiniAppController(package: pkg, persistState: false);
    addTearDown(ctrl.dispose);
    await tester
        .pumpWidget(_app(GbMiniAppHostRunner(package: pkg, controller: ctrl)));
    await tester.pumpAndSettle();
    expect(runner.views, hasLength(1));
    expect(find.byType(GbUiNodeRenderer), findsNothing);
    expect(await runner.event(id: 'body/0:field', event: 'change', value: '蛋糕'),
        true);
    await tester.pumpAndSettle();
    expect(ctrl.state['name'], '蛋糕');
    expect(jsonEncode(runner.frames.last), contains('你好，蛋糕'));
    expect(
        await runner.event(
            id: 'body/2:picker', event: 'change', value: 1, seq: 2),
        true);
    await tester.pumpAndSettle();
    expect(ctrl.state['mode'], 'steer');
    expect(
        await runner.event(
            id: 'body/1:toggle', event: 'change', value: false, seq: 3),
        true);
    await tester.pumpAndSettle();
    expect(jsonEncode(runner.frames.last['tree']), isNot(contains('你好，蛋糕')));
    expect(
        await runner.event(id: 'body/4/key:tea:button', event: 'press', seq: 4),
        true);
    await tester.pumpAndSettle();
    expect(ctrl.state['chosen'], 'tea');
    expect(jsonEncode(runner.frames), isNot(contains('set_state')));
    expect(runner.views, hasLength(1));
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets(
      'real offline SDUI diagnostics retain native metrics, key/value copy, refresh and actions',
      (tester) async {
    await tester.pumpWidget(_app(const SduiExtensionsPage()));
    await tester.pumpAndSettle();
    expect(runner.views, hasLength(1));
    final nodes = _nodes(runner.frames.first['tree'] as Map);
    expect(nodes.where((n) => n['kind'] == 'metric'), hasLength(3));
    expect(nodes.any((n) => n['props']['title'] == '复制'), isTrue);
    expect(nodes.any((n) => n['props']['title'] == '刷新诊断探针'), isTrue);
    expect(await runner.event(id: 'declared', event: 'refresh', value: 'bad'),
        false);
    expect(await runner.event(id: 'declared', event: 'refresh'), true);
    await tester.pumpAndSettle();
    expect(
        await runner.event(id: 'body/2/0:press', event: 'press', seq: 2), true);
    await tester.pumpAndSettle();
    expect(runner.frames.length, greaterThanOrEqualTo(2));
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets(
      'SDUI actions stay literal, suppress double submit and report errors inline',
      (tester) async {
    final done = Completer<String?>();
    var calls = 0;
    await tester.pumpWidget(_app(SduiSurfaceViewport(
        root: const {
          'type': 'button',
          'id': 'opaque-command',
          'label': '{{host.name}}',
          'payload': {'key': 'private-action-data'}
        },
        connected: true,
        loading: false,
        selected: 0,
        select: (_) {},
        tabs: const [],
        tier: GrassBagGlassTier.frosted,
        refresh: () {},
        reconnect: () {},
        onCopied: (_) {},
        padding: EdgeInsets.zero,
        onAction: (id, payload) {
          expect(id, 'opaque-command');
          expect(payload, {'key': 'private-action-data'});
          calls++;
          return done.future;
        },
        fallback: const Text('compat'))));
    await tester.pumpAndSettle();
    expect(jsonEncode(runner.frames), contains('{{host.name}}'));
    expect(jsonEncode(runner.frames), isNot(contains('private-action-data')));
    expect(jsonEncode(runner.frames), isNot(contains('opaque-command')));
    expect(await runner.event(id: 'body:press', event: 'press'), true);
    await tester.pumpAndSettle();
    expect(await runner.event(id: 'body:press', event: 'press', seq: 2), false);
    expect(calls, 1);
    done.complete('拒绝执行');
    await tester.pumpAndSettle();
    expect(jsonEncode(runner.frames.last), contains('拒绝执行'));
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets(
      'unsupported child falls back to complete declarative page, no partial host',
      (tester) async {
    const pkg = GbMiniAppPackage(
        id: 'dev.test.unsupported',
        name: '保留整个页面',
        initialPage: 'root',
        pages: {
          'root': GbMiniAppPageSpec(id: 'root', title: '标题', body: {
            'type': 'column',
            'children': [
              {'type': 'text', 'value': '第一行'},
              {'type': 'markdown', 'value': '**最后一行**'}
            ]
          })
        });
    await tester.pumpWidget(_app(const GbMiniAppHostRunner(package: pkg)));
    await tester.pumpAndSettle();
    expect(runner.views, isEmpty);
    expect(find.byType(GbUiNodeRenderer), findsWidgets);
    expect(find.text('第一行'), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets(
      'agent settings and search use separate bounded hosts in the split window',
      (tester) async {
    tester.view.physicalSize = const Size(1200, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_app(SettingsPage(
        initialSection: SettingsSection.agentRuntime, onOpenWebUi: () {})));
    await tester.pumpAndSettle();
    expect(runner.views, hasLength(2));
    expect(jsonEncode(runner.frames), contains('detail:agent-runtime'));
    expect(jsonEncode(runner.frames), contains('未连接 DSH'));
    expect(jsonEncode(runner.frames), contains('settings:search'));
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets(
      'editing a single SDUI schema form survives compatibility switch and save failures',
      (tester) async {
    final calls = <Map<String, dynamic>?>[];
    await tester.pumpWidget(_app(SduiSurfaceViewport(
        root: const {
          'type': 'schema_form',
          'schema': {
            'type': 'object',
            'properties': {
              'option': {'type': 'boolean'},
              'group': {
                'type': 'object',
                'properties': {
                  'name': {'type': 'string'}
                }
              }
            }
          },
          'values': {'option': true},
          'submitActionId': 'private-submit'
        },
        connected: true,
        loading: false,
        selected: 0,
        select: (_) {},
        tabs: const [],
        tier: GrassBagGlassTier.frosted,
        refresh: () {},
        reconnect: () {},
        onCopied: (_) {},
        padding: EdgeInsets.zero,
        onAction: (id, payload) {
          expect(id, 'private-submit');
          calls.add(payload);
          return '配置版本冲突';
        },
        fallback: const Text('compat'))));
    await tester.pumpAndSettle();
    expect(
        await runner.event(
            id: 'field:group/name', event: 'change', value: '保留草稿'),
        true);
    await tester.pumpAndSettle();
    GrassBagAppleNativeUi.enabled.value = false;
    await tester.pumpAndSettle();
    expect(find.text('保留草稿'), findsOneWidget);
    GrassBagAppleNativeUi.enabled.value = true;
    await tester.pumpAndSettle();
    expect(jsonEncode(runner.frames.last), contains('保留草稿'));
    expect(await runner.event(id: 'save', event: 'press'), true);
    await tester.pumpAndSettle();
    expect(calls, [
      {
        'option': true,
        'group': {'name': '保留草稿'}
      }
    ]);
    expect(find.text('保留草稿'), findsOneWidget);
    expect(find.text('配置版本冲突'), findsOneWidget);
    expect(jsonEncode(runner.frames), isNot(contains('private-submit')));
    expect(jsonEncode(runner.frames), isNot(contains('配置版本冲突')));
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('destructive JSON action still needs the original confirmation',
      (tester) async {
    const pkg = GbMiniAppPackage(
        id: 'dev.test.confirm',
        name: '确认',
        initialPage: 'root',
        initialState: {
          'count': 1
        },
        pages: {
          'root': GbMiniAppPageSpec(id: 'root', title: '测试', body: {
            'type': 'button',
            'label': '重置',
            'style': 'danger',
            'action': {
              'type': 'set_state',
              'target': 'count',
              'value': 0,
              'confirmMessage': '请确认是否重置？',
              'destructive': true
            },
          })
        });
    final ctrl = GbMiniAppController(package: pkg, persistState: false);
    addTearDown(ctrl.dispose);
    await tester
        .pumpWidget(_app(GbMiniAppHostRunner(package: pkg, controller: ctrl)));
    await tester.pumpAndSettle();
    expect(await runner.event(id: 'body:button', event: 'press'), true);
    await tester.pumpAndSettle();
    expect(ctrl.state['count'], 1);
    expect(find.text('请确认是否重置？'), findsOneWidget);
    await tester.tap(find.text('取消').last);
    await tester.pumpAndSettle();
    expect(ctrl.state['count'], 1);
    expect(await runner.event(id: 'body:button', event: 'press', seq: 2), true);
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认').last);
    await tester.pumpAndSettle();
    expect(ctrl.state['count'], 0);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
}
