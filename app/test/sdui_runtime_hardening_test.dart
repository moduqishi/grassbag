import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/sdui/schemastery_form.dart';
import 'package:grassbag/ui/sdui/sdui_renderer.dart';
import 'package:grassbag/ui/sdui/sdui_security.dart';
import 'package:grassbag/ui/sdui/sdui_surface.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';

Widget _wrapTestApp(Widget child, {Size? size}) {
  Widget body = Scaffold(
    body: SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: child,
    ),
  );
  if (size != null) {
    body = MediaQuery(
      data: MediaQueryData(size: size),
      child: body,
    );
  }
  return MaterialApp(
    theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light)
        .toMaterialTheme(),
    home: body,
  );
}

class _MockNativeSurfaceRunner {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final views = <int, MethodChannel>{};
  final frames = <Map>[];

  void install() {
    messenger.setMockMethodCallHandler(
      const MethodChannel(gbSurfaceChannel),
      (call) async => {
        'version': 1,
        'kinds': [for (final k in GbElement.values) k.name],
      },
    );
    messenger.setMockMethodCallHandler(SystemChannels.platform_views,
        (call) async {
      if (call.method == 'create') {
        final args = call.arguments as Map;
        final id = args['id'] as int;
        final channel = MethodChannel('$gbSurfaceChannel/$id');
        views[id] = channel;
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'dispose') return null;
          if (call.method == 'apply') {
            frames.add(call.arguments as Map);
            return true;
          }
          return true;
        });
      }
      return null;
    });
  }

  Future<bool> sendEvent({
    required String id,
    required String event,
    Object? value,
    int seq = 1,
  }) async {
    final channel = views.values.last;
    final payload = channel.codec.encodeMethodCall(
      MethodCall('event', {
        'version': 1,
        'token': frames.last['token'],
        'revision': frames.last['revision'],
        'seq': seq,
        'id': id,
        'event': event,
        'value': value,
      }),
    );
    final completer = Completer<bool>();
    await messenger.handlePlatformMessage(channel.name, payload, (bytes) {
      completer.complete(
        bytes != null && channel.codec.decodeEnvelope(bytes) == true,
      );
    });
    return completer.future;
  }

  void dispose() {
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, null);
    messenger.setMockMethodCallHandler(
      const MethodChannel(gbSurfaceChannel),
      null,
    );
    for (final ch in views.values) {
      messenger.setMockMethodCallHandler(ch, null);
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('SDUI URL & action injection security guard', () {
    test('sduiSanitizeExternalUrl allows only valid http/https URLs', () {
      expect(
        SduiNodeRenderer.sanitizeExternalUrl('https://example.com/docs?q=1#top'),
        'https://example.com/docs?q=1#top',
      );
      expect(
        SduiNodeRenderer.sanitizeExternalUrl('http://localhost:3080/health'),
        'http://localhost:3080/health',
      );
      expect(
        SduiNodeRenderer.sanitizeExternalUrl('HTTPS://EXAMPLE.COM/path'),
        'https://example.com/path',
      );

      // Dangerous schemes must be strictly blocked.
      const blocked = [
        '',
        '   ',
        'javascript:alert(1)',
        'JavaScript:void(0)',
        'file:///etc/passwd',
        'data:text/html,<script>alert(1)</script>',
        'intent://scan/#Intent;scheme=zxing;end',
        'vbscript:msgbox(1)',
        'blob:https://example.com/123',
        'content://com.android.contacts/data',
        'tel:10086',
        'mailto:user@example.com',
        '//evil.com/path',
        '/relative/path',
        'https://',
        'http:///etc/passwd',
        'https://user:pass@evil.com/secret',
        'https://trusted.com@evil.com',
        r'https://evil.com\@trusted.com',
        'https://example.com/foo\r\nX-Inject: 1',
        'https://example.com/foo\nbar',
        'https://example.com/foo\u0000bar',
        'https://example.com/foo\u202Ebar',
        'https://example.com/has space',
      ];
      for (final raw in blocked) {
        expect(
          SduiNodeRenderer.isSafeExternalUrl(raw),
          isFalse,
          reason: 'Expected URL to be rejected: $raw',
        );
      }

      // Overlong URLs must be rejected.
      final overlong = 'https://example.com/${'a' * 2100}';
      expect(SduiNodeRenderer.isSafeExternalUrl(overlong), isFalse);
    });

    test('sduiValidateAction rejects dangerous schemes and control characters', () {
      expect(
        sduiValidateAction(
          actionId: 'refresh',
          payload: const {'url': 'https://example.com/ok', 'path': '/tmp/a'},
        ),
        isNull,
      );
      expect(
        sduiValidateAction(actionId: 'grassbag:host-capability-details'),
        isNull,
      );
      expect(
        sduiValidateAction(actionId: 'plugin.v1:check_health:fast'),
        isNull,
      );
      expect(sduiValidateAction(actionId: 'javascript:alert(1)'), isNotNull);
      expect(sduiValidateAction(actionId: 'JavaScript:void'), isNotNull);
      expect(sduiValidateAction(actionId: 'vbscript:msgbox'), isNotNull);
      expect(sduiValidateAction(actionId: 'data:text'), isNotNull);
      expect(sduiValidateAction(actionId: 'file:passwd'), isNotNull);
      expect(sduiValidateAction(actionId: 'tel:10086'), isNotNull);
      expect(sduiValidateAction(actionId: 'intent://launch'), isNotNull);
      expect(
        sduiValidateAction(actionId: 'grassbag://pair?url=https://evil.com'),
        isNotNull,
      );
      expect(sduiValidateAction(actionId: 'custom://evil/path'), isNotNull);
      expect(sduiValidateAction(actionId: 'ok\r\nInjected'), isNotNull);
      expect(
        sduiValidateAction(
          actionId: 'open',
          item: const {'url': 'file:///etc/passwd'},
        ),
        isNotNull,
      );
      expect(
        sduiValidateAction(
          actionId: 'open',
          payload: const {'href': 'data:text/html,<script>alert(1)</script>'},
        ),
        isNotNull,
      );
      expect(
        sduiValidateAction(
          actionId: 'open',
          payload: const {
            'nested': {'redirectUrl': 'intent://evil'},
          },
        ),
        isNotNull,
      );
    });

    testWidgets('markdown blocks dangerous URL schemes and permits safe https links',
        (tester) async {
      final copied = <String>[];
      await tester.pumpWidget(
        _wrapTestApp(
          SduiNodeRenderer(
            node: const {
              'type': 'markdown',
              'value': '[BadJS](javascript:alert(1))\n'
                  '[BadFile](file:///etc/passwd)\n'
                  '[BadData](data:text/html,<svg/onload=1>)\n'
                  '[BadIntent](intent://scan)\n'
                  '[BadCtrl](https://example.com/\r\nfoo)\n'
                  '[SafeLink](https://example.com/docs)',
            },
            tier: GrassBagGlassTier.solid,
            onAction: (_, __) => null,
            onCopied: copied.add,
          ),
        ),
      );
      await tester.pump();

      // Safe link has a GestureDetector; unsafe schemes are downgraded to plain TextSpans.
      expect(find.byType(GestureDetector), findsOneWidget);
      expect(find.text('SafeLink'), findsOneWidget);
      expect(copied, isEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets('button blocks unsafe actionId and payload URL schemes inline',
        (tester) async {
      var invoked = 0;
      await tester.pumpWidget(
        _wrapTestApp(
          SduiNodeRenderer(
            node: const {
              'type': 'actions',
              'items': [
                {
                  'id': 'open_external',
                  'label': '恶意跳转',
                  'payload': {'url': 'javascript:alert(1)'},
                },
                {
                  'id': 'safe_ping',
                  'label': '安全操作',
                  'payload': {'url': 'https://example.com/ping'},
                },
              ],
            },
            tier: GrassBagGlassTier.solid,
            onAction: (id, payload) {
              invoked++;
              expect(id, 'safe_ping');
              return null;
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('恶意跳转'));
      await tester.pumpAndSettle();
      expect(invoked, 0);
      expect(find.textContaining('已拦截不安全链接协议'), findsOneWidget);

      await tester.tap(find.text('安全操作'));
      await tester.pumpAndSettle();
      expect(invoked, 1);
      expect(tester.takeException(), isNull);
    });
  });

  group('SDUI DoS, cycle, depth & node budget resilience', () {
    testWidgets('survives deep nesting (>24), cyclic maps, and exponential DAGs',
        (tester) async {
      // 1. Direct cyclic map
      final cyclic = <String, dynamic>{'type': 'column'};
      cyclic['children'] = [cyclic];

      // 2. Exponential binary DAG (2^20 logical leaves, depth 20 <= 24)
      Map<String, dynamic> dag = {'type': 'text', 'value': 'leaf'};
      for (var i = 0; i < 20; i++) {
        dag = {
          'type': 'column',
          'children': [dag, dag],
        };
      }

      // 3. Over-depth chain (depth 35 > 24)
      Map<String, dynamic> deep = {'type': 'text', 'value': 'bottom'};
      for (var i = 0; i < 35; i++) {
        deep = {
          'type': 'column',
          'children': [deep],
        };
      }

      await tester.pumpWidget(
        _wrapTestApp(
          SduiNodeRenderer(
            node: {
              'type': 'column',
              'children': [cyclic, deep, dag],
            },
            tier: GrassBagGlassTier.solid,
            onAction: (_, __) => null,
          ),
        ),
      );
      await tester.pump();

      expect(find.textContaining('检测到循环引用'), findsOneWidget);
      expect(find.textContaining('嵌套层级超过上限'), findsOneWidget);
      expect(find.textContaining('节点数量超过上限'), findsWidgets);
      expect(tester.takeException(), isNull);
    });

    testWidgets('bounds oversized flat lists, table rows, markdown lines and code diffs',
        (tester) async {
      final hugeChildren = [
        for (var i = 0; i < 800; i++) {'type': 'text', 'value': 'item-$i'},
      ];
      await tester.pumpWidget(
        _wrapTestApp(
          SduiNodeRenderer(
            node: {
              'type': 'column',
              'children': hugeChildren,
            },
            tier: GrassBagGlassTier.solid,
            onAction: (_, __) => null,
          ),
        ),
      );
      await tester.pump();
      expect(find.textContaining('节点数量超过上限'), findsOneWidget);
      expect(find.text('item-799'), findsNothing);
      expect(tester.takeException(), isNull);

      // Oversized table (>200 rows) + markdown (>300 lines) + code_diff (>400 lines)
      final hugeTableRows = [
        for (var i = 0; i < 260; i++) ['r$i', 'v$i'],
      ];
      final hugeMarkdown = List.generate(350, (i) => 'md-line-$i').join('\n');
      final hugeDiff = List.generate(460, (i) => '+diff-line-$i').join('\n');

      await tester.pumpWidget(
        _wrapTestApp(
          SduiNodeRenderer(
            node: {
              'type': 'column',
              'children': [
                {
                  'type': 'table',
                  'columns': ['Key', 'Value'],
                  'rows': hugeTableRows,
                },
                {'type': 'markdown', 'value': hugeMarkdown},
                {'type': 'code_diff', 'path': 'huge.dart', 'diff': hugeDiff},
              ],
            },
            tier: GrassBagGlassTier.solid,
            onAction: (_, __) => null,
          ),
        ),
      );
      await tester.pump();
      expect(find.textContaining('表格超过 $kSduiMaxTableRows 行上限'), findsOneWidget);
      expect(find.textContaining('内容超过 $kSduiMaxMarkdownLines 行上限'), findsOneWidget);
      expect(find.textContaining('Diff 超过 $kSduiMaxCodeDiffLines 行上限'), findsOneWidget);
      expect(find.text('r259'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('row disables IntrinsicHeight for nested container/table cards and depth > 2',
        (tester) async {
      // Wide table (>=4 cols uses LayoutBuilder) inside a card inside a row must NOT crash!
      await tester.pumpWidget(
        _wrapTestApp(
          SduiNodeRenderer(
            node: const {
              'type': 'row',
              'children': [
                {
                  'type': 'card',
                  'title': 'Card A',
                  'children': [
                    {
                      'type': 'table',
                      'columns': ['C1', 'C2', 'C3', 'C4', 'C5'],
                      'rows': [
                        ['1', '2', '3', '4', '5'],
                      ],
                    },
                  ],
                },
                {
                  'type': 'card',
                  'title': 'Card B',
                  'children': [
                    {'type': 'text', 'value': 'Plain'},
                  ],
                },
              ],
            },
            tier: GrassBagGlassTier.solid,
            onAction: (_, __) => null,
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Card A'), findsOneWidget);
      expect(find.text('Card B'), findsOneWidget);
      expect(find.byType(IntrinsicHeight), findsNothing);
      expect(tester.takeException(), isNull);

      // Shallow metric row (depth == 0) preserves IntrinsicHeight visual parity.
      await tester.pumpWidget(
        _wrapTestApp(
          SduiNodeRenderer(
            node: const {
              'type': 'row',
              'children': [
                {'type': 'metric', 'label': 'M1', 'value': '1'},
                {'type': 'metric', 'label': 'M2', 'value': '2'},
              ],
            },
            tier: GrassBagGlassTier.solid,
            onAction: (_, __) => null,
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(IntrinsicHeight), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Deep metric row (depth > 2) omits IntrinsicHeight to avoid exponential layout cost.
      await tester.pumpWidget(
        _wrapTestApp(
          SduiNodeRenderer(
            node: const {
              'type': 'row',
              'children': [
                {'type': 'metric', 'label': 'M1', 'value': '1'},
                {'type': 'metric', 'label': 'M2', 'value': '2'},
              ],
            },
            tier: GrassBagGlassTier.solid,
            onAction: (_, __) => null,
            depth: 3,
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(IntrinsicHeight), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('P0 SDUI action confirm-dialog slot-swap race & state isolation', () {
    testWidgets(
        'hot-swapping action slot during open confirm dialog never executes new unconfirmed action',
        (tester) async {
      final calls = <(String, Map<String, dynamic>?)>[];
      final nodeNotifier = ValueNotifier<Map<String, dynamic>>({
        'type': 'actions',
        'items': [
          {
            'id': 'safe-check',
            'label': '执行巡检',
            'confirmText': '确认执行安全巡检？',
            'payload': {'mode': 'readonly'},
          },
        ],
      });
      addTearDown(nodeNotifier.dispose);

      await tester.pumpWidget(
        _wrapTestApp(
          ValueListenableBuilder<Map<String, dynamic>>(
            valueListenable: nodeNotifier,
            builder: (_, node, __) => SduiNodeRenderer(
              node: node,
              tier: GrassBagGlassTier.solid,
              onAction: (id, payload) {
                calls.add((id, payload));
                return null;
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Tap to open confirmation dialog.
      await tester.tap(find.text('执行巡检'));
      await tester.pumpAndSettle();
      expect(find.text('确认执行安全巡检？'), findsOneWidget);

      // Panel refreshes and replaces the button slot with a dangerous action while dialog is open!
      nodeNotifier.value = {
        'type': 'actions',
        'items': [
          {
            'id': 'wipe-all-data',
            'label': '清空全部数据',
            'style': 'danger',
            'confirmText': '高危操作！',
            'payload': {'force': true},
          },
        ],
      };
      await tester.pumpAndSettle();

      // User confirms the stale dialog -> MUST NOT execute 'wipe-all-data' (nor stale action).
      await tester.tap(find.text('确认执行'));
      await tester.pumpAndSettle();

      expect(calls, isEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'action button error and in-flight state never cross-contaminate across slot updates',
        (tester) async {
      final completer = Completer<String?>();
      final nodeNotifier = ValueNotifier<Map<String, dynamic>>({
        'type': 'actions',
        'items': [
          {'id': 'op-a', 'label': '操作 A'},
        ],
      });
      addTearDown(nodeNotifier.dispose);

      await tester.pumpWidget(
        _wrapTestApp(
          ValueListenableBuilder<Map<String, dynamic>>(
            valueListenable: nodeNotifier,
            builder: (_, node, __) => SduiNodeRenderer(
              node: node,
              tier: GrassBagGlassTier.solid,
              onAction: (id, _) => id == 'op-a' ? completer.future : null,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('操作 A'));
      await tester.pump();
      expect(find.text('执行中…'), findsOneWidget);

      // Replace slot with op-b while op-a is still pending.
      nodeNotifier.value = {
        'type': 'actions',
        'items': [
          {'id': 'op-b', 'label': '操作 B'},
        ],
      };
      await tester.pumpAndSettle();
      expect(find.text('操作 B'), findsOneWidget);

      // Complete stale op-a with error -> must NOT appear on op-b!
      completer.complete('A 过期失败');
      await tester.pumpAndSettle();
      expect(find.text('A 过期失败'), findsNothing);
      expect(find.text('操作 B'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('Malformed schema, non-finite numbers & type mismatch resilience', () {
    test('sduiResolveSliderBounds rejects NaN, Infinity, min>=max and invalid divisions', () {
      expect(
        sduiResolveSliderBounds(
          minimum: double.nan,
          maximum: 10,
          isInteger: true,
        ),
        isNull,
      );
      expect(
        sduiResolveSliderBounds(
          minimum: 0,
          maximum: double.infinity,
          isInteger: false,
        ),
        isNull,
      );
      expect(
        sduiResolveSliderBounds(minimum: 50, maximum: 10, isInteger: true),
        isNull,
      );
      expect(
        sduiResolveSliderBounds(minimum: 5, maximum: 5, isInteger: false),
        isNull,
      );
      final tinyInt =
          sduiResolveSliderBounds(minimum: 0, maximum: 0.3, isInteger: true);
      expect(tinyInt, isNotNull);
      expect(tinyInt!.divisions, isNull);
      final validInt =
          sduiResolveSliderBounds(minimum: 0, maximum: 10, isInteger: true);
      expect(validInt, isNotNull);
      expect(validInt!.divisions, 10);

      expect(sduiClampSliderValue(double.nan, min: 2, max: 8), 2.0);
      expect(sduiClampSliderValue(double.infinity, min: 2, max: 8), 2.0);
      expect(sduiClampSliderValue(99, min: 2, max: 8), 8.0);
    });

    testWidgets(
        'SchemasteryForm survives NaN/Infinity/min>max sliders, cyclic initialValues, and JSON toggle',
        (tester) async {
      final cyclicInit = <String, dynamic>{
        'badSlider': double.nan,
        'infNum': double.infinity,
        'inverted': 25,
        'flag': 'not-a-bool',
        'tags': 12345,
        'nested': 'not-a-map',
      };
      cyclicInit['self'] = cyclicInit;

      Map<String, dynamic>? submitted;
      await tester.pumpWidget(
        _wrapTestApp(
          SchemasteryForm(
            schema: const {
              'type': 'object',
              'properties': {
                'badSlider': {
                  'type': 'integer',
                  'title': '异常滑块',
                  'minimum': double.nan,
                  'maximum': 10,
                },
                'infNum': {
                  'type': 'number',
                  'title': '无穷边界',
                  'minimum': double.negativeInfinity,
                  'maximum': double.infinity,
                },
                'inverted': {
                  'type': 'integer',
                  'title': '倒挂范围',
                  'minimum': 100,
                  'maximum': 10,
                },
                'tinyInt': {
                  'type': 'integer',
                  'title': '零分段整数',
                  'minimum': 0,
                  'maximum': 0.2,
                },
                'goodSlider': {
                  'type': 'number',
                  'title': '正常滑块',
                  'minimum': 0,
                  'maximum': 10,
                },
                'flag': {'type': 'boolean', 'title': '开关'},
                'tags': {
                  'type': 'array',
                  'title': '标签',
                  'items': {'type': 'string'},
                },
              },
            },
            initialValues: cyclicInit,
            tier: GrassBagGlassTier.solid,
            onSubmit: (v) async {
              submitted = v;
              return null;
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Valid bounded sliders (including tinyInt with divisions: null) render cleanly without crashing.
      expect(find.byType(GrassBagGlassSlider), findsNWidgets(2));
      for (final slider
          in tester.widgetList<GrassBagGlassSlider>(find.byType(GrassBagGlassSlider))) {
        expect(slider.min < slider.max, isTrue);
        expect(slider.divisions == null || slider.divisions! > 0, isTrue);
      }
      expect(find.text('异常滑块'), findsOneWidget);
      expect(find.text('倒挂范围'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Switching to JSON source mode with NaN/Infinity/cycle must NEVER throw JsonUnsupportedObjectError.
      await tester.tap(find.text('JSON 源码'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      await tester.tap(find.text('保存配置'));
      await tester.pumpAndSettle();
      expect(submitted, isNotNull);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'SduiNodeRenderer survives type mismatches, non-finite chart points & untyped maps',
        (tester) async {
      final untypedInner = <Object?, Object?>{
        1: 'non-string-key',
        'type': 'text',
        'value': 'Recovered',
      };
      await tester.pumpWidget(
        _wrapTestApp(
          SduiNodeRenderer(
            node: {
              'type': 'column',
              'gap': double.nan,
              'children': [
                untypedInner,
                {'type': 'row', 'children': 'not-a-list'},
                {'type': 'kv_list', 'items': 123},
                {'type': 'table', 'columns': 'bad', 'rows': ['bad', [1, null]]},
                {
                  'type': 'chart',
                  'chartType': 'line',
                  'series': [
                    {
                      'name': 'Latency',
                      'points': [
                        {'x': 't1', 'y': double.nan},
                        {'x': 't2', 'y': double.infinity},
                        {'x': 't3', 'y': -5},
                        {'x': 't4', 'y': 42},
                      ],
                    },
                  ],
                },
                {
                  'type': 'progress',
                  'label': 'Broken',
                  'value': double.infinity,
                  'max': double.nan,
                },
              ],
            },
            tier: GrassBagGlassTier.solid,
            onAction: (_, __) => null,
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Recovered'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('Lifecycle, timer & controller leak prevention', () {
    testWidgets(
        'SchemasteryForm cleans up error-copy timer, numeric debounce timers & stale schema errors',
        (tester) async {
      final schemaNotifier = ValueNotifier<Map<String, dynamic>>({
        'type': 'object',
        'properties': {
          'port': {'type': 'integer', 'title': '端口'},
          'name': {'type': 'string', 'title': '名称'},
        },
      });
      addTearDown(schemaNotifier.dispose);

      var failNext = true;
      Map<String, dynamic>? lastSaved;

      await tester.pumpWidget(
        _wrapTestApp(
          ValueListenableBuilder<Map<String, dynamic>>(
            valueListenable: schemaNotifier,
            builder: (_, schema, __) => SchemasteryForm(
              schema: schema,
              initialValues: const {'port': 3080, 'name': 'alpha'},
              tier: GrassBagGlassTier.solid,
              onSubmit: (v) async {
                if (failNext) return '模拟保存失败';
                lastSaved = v;
                return null;
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Enter invalid number in 'port' (starts 450ms debounce timer + pending error).
      await tester.enterText(find.byType(EditableText).first, 'not-a-number');
      await tester.pump(const Duration(milliseconds: 100));

      // Hot-update schema removing 'port': stale timer & error MUST be cleared so save succeeds!
      schemaNotifier.value = const {
        'type': 'object',
        'properties': {
          'name': {'type': 'string', 'title': '名称'},
        },
      };
      await tester.pumpAndSettle();

      // Trigger a save error, tap '复制报错' (starts 1400ms timer), then unmount immediately.
      await tester.tap(find.textContaining('保存配置'));
      await tester.pumpAndSettle();
      expect(find.text('复制报错'), findsOneWidget);

      await tester.tap(find.text('复制报错'));
      await tester.pump();

      // Now verify save works when failNext = false.
      failNext = false;
      await tester.tap(find.textContaining('保存配置'));
      await tester.pumpAndSettle();
      expect(lastSaved?['name'], 'alpha');

      // Re-trigger copy-error timer and immediately unmount before timer fires!
      failNext = true;
      await tester.tap(find.textContaining('保存配置'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('复制报错'));
      await tester.pump();

      // Dispose widget immediately -> must leave ZERO pending timers or setState errors!
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 2));
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'SchemasteryForm drops stale in-flight save callbacks after unmount or schema swap',
        (tester) async {
      final firstSave = Completer<String?>();
      final schemaNotifier = ValueNotifier<Map<String, dynamic>>({
        'type': 'object',
        'properties': {
          'a': {'type': 'string', 'title': '字段 A'},
        },
      });
      addTearDown(schemaNotifier.dispose);

      await tester.pumpWidget(
        _wrapTestApp(
          ValueListenableBuilder<Map<String, dynamic>>(
            valueListenable: schemaNotifier,
            builder: (_, schema, __) => SchemasteryForm(
              schema: schema,
              initialValues: const {'a': 'v1'},
              tier: GrassBagGlassTier.solid,
              onSubmit: (_) => firstSave.future,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('保存配置'));
      await tester.pump();

      // Hot-update schema while save is in flight.
      schemaNotifier.value = const {
        'type': 'object',
        'properties': {
          'b': {'type': 'string', 'title': '字段 B'},
        },
      };
      await tester.pumpAndSettle();

      // Complete stale save with error -> must NOT show on the new schema!
      firstSave.complete('旧表单报错');
      await tester.pumpAndSettle();
      expect(find.text('旧表单报错'), findsNothing);
      expect(find.text('字段 B'), findsOneWidget);

      // Unmount cleanly.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    testWidgets('_SduiTabsNode clamps selected tab safely when tab list shrinks',
        (tester) async {
      final tabsNotifier = ValueNotifier<Map<String, dynamic>>({
        'type': 'tabs',
        'items': [
          {'label': 'Tab 1', 'child': {'type': 'text', 'value': 'Body 1'}},
          {'label': 'Tab 2', 'child': {'type': 'text', 'value': 'Body 2'}},
          {'label': 'Tab 3', 'child': {'type': 'text', 'value': 'Body 3'}},
        ],
      });
      addTearDown(tabsNotifier.dispose);

      await tester.pumpWidget(
        _wrapTestApp(
          ValueListenableBuilder<Map<String, dynamic>>(
            valueListenable: tabsNotifier,
            builder: (_, node, __) => SduiNodeRenderer(
              node: node,
              tier: GrassBagGlassTier.solid,
              onAction: (_, __) => null,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Tab 3'));
      await tester.pumpAndSettle();
      expect(find.text('Body 3'), findsOneWidget);

      // Shrink to 1 tab -> must clamp to index 0 with zero RangeError.
      tabsNotifier.value = const {
        'type': 'tabs',
        'items': [
          {'label': 'Only Tab', 'child': {'type': 'text', 'value': 'Body Only'}},
        ],
      };
      await tester.pumpAndSettle();
      expect(find.text('Body Only'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('SduiSurfaceViewport & schema_surface native bridge safety', () {
    late _MockNativeSurfaceRunner runner;

    setUp(() {
      GrassBagAppleNativeUi.enabled.value = true;
      runner = _MockNativeSurfaceRunner()..install();
    });

    tearDown(() {
      runner.dispose();
      GrassBagAppleNativeUi.enabled.value = true;
    });

    testWidgets(
        'SduiSurfaceViewport guards picker type/bounds, blocks unsafe action URLs & omits DSH hardcoding',
        (tester) async {
      final selectedTabs = <int>[];
      var actionCalls = 0;

      await tester.pumpWidget(
        MaterialApp(
          theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark)
              .toMaterialTheme(),
          builder: (_, c) => GbPageRoot(child: c!),
          home: SduiSurfaceViewport(
            root: const {
              'type': 'button',
              'id': 'evil-link',
              'label': '跳转',
              'payload': {'url': 'javascript:alert(1)'},
            },
            padding: EdgeInsets.zero,
            connected: false,
            loading: false,
            tabs: const ['面板 A', '面板 B'],
            selected: 0,
            select: selectedTabs.add,
            tier: GrassBagGlassTier.frosted,
            refresh: () {},
            reconnect: () {},
            onCopied: (_) {},
            onAction: (_, __) {
              actionCalls++;
              return null;
            },
            fallback: const Text('fallback'),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Offline banner uses neutral wording without hardcoded DSH branding.
      final wire = jsonEncode(runner.frames.first);
      expect(wire, contains('未连接主机 · 重试连接'));
      expect(wire, isNot(contains('DSH')));

      // Malformed/out-of-range picker change events must NOT throw TypeError/RangeError.
      await runner.sendEvent(id: 'tabs', event: 'change', value: 'bad-string', seq: 1);
      await runner.sendEvent(id: 'tabs', event: 'change', value: 99, seq: 2);
      await runner.sendEvent(id: 'tabs', event: 'change', value: -1, seq: 3);
      await tester.pumpAndSettle();
      expect(selectedTabs, isEmpty);

      // Valid numeric index succeeds.
      await runner.sendEvent(id: 'tabs', event: 'change', value: 1, seq: 4);
      await tester.pumpAndSettle();
      expect(selectedTabs, [1]);

      // Unsafe action payload URL is blocked before onAction.
      await runner.sendEvent(id: 'body:press', event: 'press', seq: 5);
      await tester.pumpAndSettle();
      expect(actionCalls, 0);
      expect(jsonEncode(runner.frames.last), contains('已拦截不安全链接协议'));
      expect(tester.takeException(), isNull);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets(
        'SchemasteryForm ownsViewport safely falls back when slider initialValue is NaN',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark)
              .toMaterialTheme(),
          builder: (_, c) => GbPageRoot(child: c!),
          home: Scaffold(
            body: SchemasteryForm(
              ownsViewport: true,
              schema: const {
                'type': 'object',
                'properties': {
                  'level': {
                    'type': 'integer',
                    'title': '级别',
                    'minimum': 0,
                    'maximum': 10,
                  },
                },
              },
              initialValues: const {'level': double.nan},
              tier: GrassBagGlassTier.frosted,
              onSubmit: (_) async => null,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('级别'), findsOneWidget);
      expect(tester.takeException(), isNull);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  });

  group('Rule 5 decoupling cleanliness in app/lib/ui/sdui/**', () {
    String readSduiFile(String name) {
      final direct = File('lib/ui/sdui/$name');
      if (direct.existsSync()) return direct.readAsStringSync();
      return File('app/lib/ui/sdui/$name').readAsStringSync();
    }

    test('schema_surface, sdui_surface, sdui_renderer and sdui_security contain zero DSH hardcodings', () {
      for (final file in const [
        'schema_surface.dart',
        'sdui_surface.dart',
        'sdui_renderer.dart',
        'sdui_security.dart',
      ]) {
        final content = readSduiFile(file);
        expect(content.contains('kDshFieldCatalog'), isFalse, reason: file);
        expect(content.contains('kDshOptionLabels'), isFalse, reason: file);
        expect(content.contains('正在写入 DSH'), isFalse, reason: file);
        expect(content.contains('未连接到 DSH'), isFalse, reason: file);
        expect(content.contains('kernel/dsh/'), isFalse, reason: file);
      }
    });
  });
}
