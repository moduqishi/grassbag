import 'dart:convert';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ScriptingEngine engine;
  late MiniAppHostBridge bridge;
  setUp(() {
    final pkg = createBlankScriptingTemplate();
    bridge = MiniAppHostBridge(package: pkg, persistKv: false);
    engine = ScriptingEngine(
        files: pkg.files,
        entryFile: pkg.entryFile,
        hostBindingsBuilder: bridge.buildBindings);
  });
  tearDown(() {
    engine.dispose();
    bridge.dispose();
  });

  test('starter TSX → stable UI tree → native events → original reactive hooks',
      () async {
    await engine.start();
    GbSurfaceTree render() {
      final vnode = engine.renderResolvedTree();
      expect(engine.lastError, isNull);
      expect(vnode, isNotNull);
      return ScriptingSurface.compile(vnode!, engine)!;
    }

    final first = render();
    final wire = first.root.toWire();
    expect(jsonEncode(wire), isNot(contains('setFocusMode')));
    expect(const StandardMessageCodec().encodeMessage(wire), isNotNull);
    expect(first.nodes.values.where((n) => n.kind == GbElement.button),
        hasLength(2));
    final toggle =
        first.nodes.values.singleWhere((n) => n.kind == GbElement.toggle);
    expect(toggle.props['value'], true);
    expect(first.dispatch(toggle.id, GbInput.change, false), true);
    await Future<void>.delayed(Duration.zero);
    final second = render();
    expect(second.nodes[toggle.id]!.props['value'], false);
    expect(jsonEncode(second.root.toWire()), contains('节能'));
    final stepper =
        first.nodes.values.singleWhere((n) => n.kind == GbElement.stepper);
    expect(second.dispatch(stepper.id, GbInput.change, 4.0), true);
    await Future<void>.delayed(Duration.zero);
    final third = render();
    expect(third.nodes[stepper.id]!.props['value'], 4);
    expect(jsonEncode(third.root.toWire()), contains('进度 4/10'));
  });

  test(
      'unsupported subtrees, modifiers, malformed values or duplicate keys reject the entire page',
      () {
    for (final root in [
      const ScriptingVNode(
          tag: 'VStack', children: [ScriptingVNode(tag: 'WebView')]),
      const ScriptingVNode(tag: 'VStack', props: {
        'sheet': {'isPresented': true}
      }),
      const ScriptingVNode(tag: 'Slider', props: {'value': double.nan}),
      const ScriptingVNode(tag: 'HStack', children: [
        ScriptingVNode(tag: 'Text', key: 'a'),
        ScriptingVNode(tag: 'Text', key: 'a')
      ]),
    ]) {
      expect(ScriptingSurface.compile(root, engine), isNull);
    }
  });

  test('stale, repeated, malformed or disabled events never fire closures', () {
    var count = 0;
    const id = GbNodeId('counter');
    final node = GbElementNode(
        id: id,
        kind: GbElement.stepper,
        props: {'min': 0, 'max': 10, 'step': 2, 'value': 0},
        handlers: {GbInput.change: (_) => count++});
    final tree = GbSurfaceTree(node);
    final session = GbSurfaceSession(7)..update(tree);
    final p = <String, Object>{
      'version': 1,
      'token': 7,
      'revision': 1,
      'id': 'counter',
      'event': 'change',
      'value': 4,
      'seq': 1
    };
    for (final bad in [
      {'token': 6},
      {'version': 2},
      {'revision': 0},
      {'id': 'unknown'},
      {'event': 'press'},
      {'value': double.nan},
      {'value': 3.3},
      {'value': 11},
      {'value': '4'}
    ]) {
      expect(session.receive({...p, ...bad}), false);
    }
    expect(session.receive(p), true);
    expect(session.receive(p), false);
    session.update(GbSurfaceTree(GbElementNode(
        id: const GbNodeId('root'),
        kind: GbElement.column,
        props: {'disabled': true},
        children: [node])));
    expect(session.receive({...p, 'seq': 2, 'revision': 2}), false);
    session.update(tree);
    session.close();
    expect(session.receive({...p, 'seq': 3, 'revision': 3}), false);
    expect(count, 1);
  });
}
