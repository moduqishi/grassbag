import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/ui_adapter/scripting_modules.dart';
import 'package:grassbag/ui_adapter/scripting_runtime.dart';

ScriptingEngine _createEngine(
  String code, {
  String Function()? colorSchemeProvider,
  Map<String, dynamic> Function()? themeSnapshotProvider,
  bool Function()? reducedMotionProvider,
}) {
  return ScriptingEngine(
    files: <String, String>{'index.tsx': code},
    entryFile: 'index.tsx',
    hostBindingsBuilder: (_) => const <String, Object?>{},
    colorSchemeProvider: colorSchemeProvider,
    themeSnapshotProvider: themeSnapshotProvider,
    reducedMotionProvider: reducedMotionProvider,
  );
}

List<String> _collectTextNodes(ScriptingVNode? root) {
  final texts = <String>[];
  void walk(Object? node) {
    if (node == null) return;
    if (node is ScriptingVNode) {
      if (node.tag == 'Text') {
        final buf = StringBuffer();
        for (final child in node.children) {
          if (child != null && child is! ScriptingVNode) {
            buf.write(child.toString());
          }
        }
        texts.add(buf.toString());
      } else {
        for (final child in node.children) {
          walk(child);
        }
      }
    } else if (node is List) {
      for (final item in node) {
        walk(item);
      }
    }
  }

  walk(root);
  return texts;
}

ScriptingVNode? _findFirstNode(ScriptingVNode? root, bool Function(ScriptingVNode) predicate) {
  if (root == null) return null;
  if (predicate(root)) return root;
  for (final child in root.children) {
    if (child is ScriptingVNode) {
      final hit = _findFirstNode(child, predicate);
      if (hit != null) return hit;
    }
  }
  return null;
}

void main() {
  group('Authoritative "scripting" module exports', () {
    test('registers ThemeProvider, useTheme, useReducedMotion, ErrorBoundary, and memo in both static catalog and runtime',
        () async {
      const requiredSymbols = <String>[
        'ThemeProvider',
        'useTheme',
        'useReducedMotion',
        'ErrorBoundary',
        'memo',
      ];
      final engine = _createEngine(
        '''
import { ThemeProvider, useTheme, useReducedMotion, ErrorBoundary, memo, React, Text } from "scripting";
export const types = {
  ThemeProvider: typeof ThemeProvider,
  useTheme: typeof useTheme,
  useReducedMotion: typeof useReducedMotion,
  ErrorBoundary: typeof ErrorBoundary,
  memo: typeof memo,
  reactMemo: typeof React.memo,
  reactThemeProvider: typeof React.ThemeProvider,
  reactErrorBoundary: typeof React.ErrorBoundary,
};
export default function App() { return <Text>ok</Text>; }
''',
      );
      addTearDown(engine.dispose);

      for (final sym in requiredSymbols) {
        expect(kScriptingBuiltinRuntimeSymbols, contains(sym));
        expect(kScriptingBuiltinExports, contains(sym));
        expect(isScriptingBuiltinExport(sym), isTrue, reason: 'missing static export $sym');
        expect(engine.registeredExportNames, contains(sym), reason: 'missing runtime export $sym');
      }

      // Static catalog must remain 100% in sync with runtime exports (zero drift).
      for (final sym in kScriptingBuiltinExports) {
        expect(
          engine.registeredExportNames,
          contains(sym),
          reason: 'static symbol "$sym" missing from ScriptingEngine.registeredExportNames',
        );
      }

      final exports = await engine.loadModuleExports();
      final types = exports['types'] as Map;
      expect(types['ThemeProvider'], 'function');
      expect(types['useTheme'], 'function');
      expect(types['useReducedMotion'], 'function');
      expect(types['ErrorBoundary'], 'function');
      expect(types['memo'], 'function');
      expect(types['reactMemo'], 'function');
      expect(types['reactThemeProvider'], 'function');
      expect(types['reactErrorBoundary'], 'function');
    });
  });

  group('ThemeProvider, useTheme() & useReducedMotion()', () {
    test('provides built-in iOS 27 liquidGlass theme snapshot and false reducedMotion by default', () async {
      final engine = _createEngine(
        '''
import { VStack, Text, useTheme, useReducedMotion } from "scripting";
export default function App() {
  const theme = useTheme();
  const reduced = useReducedMotion();
  return (
    <VStack>
      <Text>{theme.preset}|{theme.surfaceStyle}|{String(theme.isDark)}|{theme.colorScheme}</Text>
      <Text>{theme.colors.primary}|{theme.radius.card}|{theme.glass.blur}|{theme.typography.fontFamily}</Text>
      <Text>reduced={String(reduced)}</Text>
    </VStack>
  );
}
''',
        colorSchemeProvider: () => 'light',
      );
      addTearDown(engine.dispose);

      await engine.start();
      final tree = engine.renderResolvedTree();
      expect(engine.lastError, isNull);
      final texts = _collectTextNodes(tree);
      expect(texts, <String>[
        'liquidGlass|liquidGlass|false|light',
        '#0284C7|20.0|20.0|system',
        'reduced=false',
      ]);
    });

    test('reads injected themeSnapshotProvider and reducedMotionProvider reactively across renders', () async {
      var hostTheme = <String, dynamic>{
        'preset': 'editorial',
        'surfaceStyle': 'solid',
        'isDark': false,
        'accentColor': '#B85D3B',
        'colors': <String, dynamic>{'primary': '#B85D3B', 'surface': '#FBF8F3'},
        'radius': <String, dynamic>{'card': 15.0},
        'glass': <String, dynamic>{'blur': 0.0, 'opacity': 1.0},
        'typography': <String, dynamic>{'fontFamily': 'editorial', 'scale': 1.05},
      };
      var hostReducedMotion = false;

      final engine = _createEngine(
        '''
import { VStack, Text, useTheme, useReducedMotion } from "scripting";
export default function App() {
  const theme = useTheme();
  const reduced = useReducedMotion();
  return (
    <VStack>
      <Text>{theme.preset}|{theme.surfaceStyle}|{theme.colors.primary}|{theme.colors.surface}|{theme.typography.fontFamily}</Text>
      <Text>dark={String(theme.isDark)}|radius={theme.radius.card}|reduced={String(reduced)}</Text>
    </VStack>
  );
}
''',
        themeSnapshotProvider: () => hostTheme,
        reducedMotionProvider: () => hostReducedMotion,
      );
      addTearDown(engine.dispose);

      await engine.start();
      var texts = _collectTextNodes(engine.renderResolvedTree());
      expect(texts, <String>[
        'editorial|solid|#B85D3B|#FBF8F3|editorial',
        'dark=false|radius=15.0|reduced=false',
      ]);

      // Host updates theme & reduced motion dynamically
      hostTheme = <String, dynamic>{
        'preset': 'minimalFlat',
        'surfaceStyle': 'outlined',
        'isDark': true,
        'colors': <String, dynamic>{'primary': '#60A5FA', 'surface': '#111318'},
        'radius': <String, dynamic>{'card': 12.0},
        'typography': <String, dynamic>{'fontFamily': 'mono'},
      };
      hostReducedMotion = true;

      texts = _collectTextNodes(engine.renderResolvedTree());
      expect(texts, <String>[
        'minimalFlat|outlined|#60A5FA|#111318|mono',
        'dark=true|radius=12.0|reduced=true',
      ]);
    });

    test('supports nested ThemeProvider value/theme/shorthand overrides without polluting parent or siblings',
        () async {
      final hostSnapshot = <String, dynamic>{
        'preset': 'liquidGlass',
        'surfaceStyle': 'liquidGlass',
        'isDark': false,
        'accentColor': '#0284C7',
        'colors': <String, dynamic>{'primary': '#0284C7', 'surface': '#FFFFFF'},
      };

      final engine = _createEngine(
        '''
import { VStack, Text, ThemeProvider, useTheme, useReducedMotion } from "scripting";

function Probe({ id }: { id: string }) {
  const t = useTheme();
  const reduced = useReducedMotion();
  // Mutating returned snapshot must never pollute parent or sibling probes.
  t.preset = "mutated";
  t.colors.primary = "#000000";
  const fresh = useTheme();
  return (
    <Text>
      {id}:{fresh.preset}|{fresh.surfaceStyle}|{fresh.accentColor}|{fresh.colors.primary}|{fresh.colors.surface}|rm={String(reduced)}
    </Text>
  );
}

export default function App() {
  return (
    <VStack>
      <Probe id="before" />
      <ThemeProvider preset="editorial" accentColor="#B85D3B">
        <Probe id="outer" />
        <ThemeProvider theme={{ surfaceStyle: "frosted", reducedMotion: true }} value={{ colors: { surface: "#FFF7ED" } }}>
          <Probe id="inner" />
        </ThemeProvider>
        <Probe id="outerAfter" />
      </ThemeProvider>
      <Probe id="after" />
    </VStack>
  );
}
''',
        themeSnapshotProvider: () => hostSnapshot,
        reducedMotionProvider: () => false,
      );
      addTearDown(engine.dispose);

      await engine.start();
      final texts = _collectTextNodes(engine.renderResolvedTree());
      expect(engine.lastError, isNull);
      expect(texts, <String>[
        'before:liquidGlass|liquidGlass|#0284C7|#0284C7|#FFFFFF|rm=false',
        'outer:editorial|solid|#B85D3B|#B85D3B|#FFFFFF|rm=false',
        'inner:editorial|frosted|#B85D3B|#B85D3B|#FFF7ED|rm=true',
        'outerAfter:editorial|solid|#B85D3B|#B85D3B|#FFFFFF|rm=false',
        'after:liquidGlass|liquidGlass|#0284C7|#0284C7|#FFFFFF|rm=false',
      ]);
      // Host map itself must remain completely untouched
      expect(hostSnapshot['preset'], 'liquidGlass');
      expect((hostSnapshot['colors'] as Map)['primary'], '#0284C7');
    });
  });

  group('ErrorBoundary component-level isolation & resource guards', () {
    test('captures child throw, invokes onError, renders element/function/default fallbacks, and preserves siblings',
        () async {
      final engine = _createEngine(
        '''
import { VStack, Text, ErrorBoundary } from "scripting";

export const capturedErrors: Array<{ message: string; hasStack: boolean; isErr: boolean }> = [];
export let fallbackEvalCount = 0;

function Broken({ reason }: { reason: string }) {
  throw new Error(reason);
}

function StringThrower() {
  throw "plain-boom";
}

function LazyFallback() {
  fallbackEvalCount++;
  return <Text>lazy-element-fallback</Text>;
}

export default function App() {
  return (
    <VStack>
      <Text>sibling-before</Text>
      <ErrorBoundary fallback={<LazyFallback />}>
        <Text>healthy-child</Text>
      </ErrorBoundary>
      <ErrorBoundary
        fallback={<Text>element-fallback</Text>}
        onError={(err, info) => {
          capturedErrors.push({
            message: err.message,
            hasStack: typeof info.componentStack === "string" && info.componentStack.length > 0,
            isErr: err instanceof Error,
          });
        }}
      >
        <Broken reason="card-crashed" />
      </ErrorBoundary>
      <ErrorBoundary
        fallback={(err) => <Text>fn-fallback:{err.message}</Text>}
        onError={(err, info) => {
          capturedErrors.push({
            message: err.message,
            hasStack: Boolean(info.boundaryPath),
            isErr: err instanceof Error,
          });
        }}
      >
        <StringThrower />
      </ErrorBoundary>
      <ErrorBoundary>
        <Broken reason="default-banner-error" />
      </ErrorBoundary>
      <Text>sibling-after</Text>
    </VStack>
  );
}
''',
      );
      addTearDown(engine.dispose);

      await engine.start();
      final tree = engine.renderResolvedTree();
      expect(engine.lastError, isNull);
      expect(engine.consoleErrorCount, 0);

      final texts = _collectTextNodes(tree);
      expect(texts, <String>[
        'sibling-before',
        'healthy-child',
        'element-fallback',
        'fn-fallback:plain-boom',
        'sibling-after',
      ]);

      // Default fallback rendered as safe AlertBanner VNode
      final banner = _findFirstNode(tree, (n) => n.tag == 'AlertBanner');
      expect(banner, isNotNull);
      expect(banner!.props['tone'], 'error');
      expect(banner.props['message'], 'default-banner-error');
      expect(banner.props['errorBoundaryFallback'], isTrue);

      final exports = await engine.loadModuleExports();
      // Healthy boundary never evaluated its element fallback component!
      expect(exports['fallbackEvalCount'], 0);
      final captured = exports['capturedErrors'] as List;
      expect(captured, hasLength(2));
      expect((captured[0] as Map)['message'], 'card-crashed');
      expect((captured[0] as Map)['hasStack'], isTrue);
      expect((captured[0] as Map)['isErr'], isTrue);
      expect((captured[1] as Map)['message'], 'plain-boom');
      expect((captured[1] as Map)['hasStack'], isTrue);
      expect((captured[1] as Map)['isErr'], isTrue);
    });

    test('recovers cleanly when triggering state flips back to healthy and isolates nested boundaries', () async {
      final engine = _createEngine(
        '''
import { VStack, Text, Button, ErrorBoundary, useState } from "scripting";

function MaybeCrash({ shouldCrash }: { shouldCrash: boolean }) {
  if (shouldCrash) throw new Error("temporary-failure");
  return <Text>recovered-ok</Text>;
}

export default function App() {
  const [broken, setBroken] = useState(true);
  return (
    <VStack>
      <ErrorBoundary fallback={<Text>outer-should-not-trigger</Text>}>
        <Text>outer-sibling</Text>
        <ErrorBoundary
          fallback={(err) => (
            <VStack>
              <Text>inner-caught:{err.message}</Text>
              <Button title="Retry" action={() => setBroken(false)} />
            </VStack>
          )}
        >
          <MaybeCrash shouldCrash={broken} />
        </ErrorBoundary>
      </ErrorBoundary>
    </VStack>
  );
}
''',
      );
      addTearDown(engine.dispose);

      await engine.start();
      final tree1 = engine.renderResolvedTree();
      expect(engine.lastError, isNull);
      expect(_collectTextNodes(tree1), <String>['outer-sibling', 'inner-caught:temporary-failure']);

      final retryBtn = _findFirstNode(tree1, (n) => n.tag == 'Button' && n.props['title'] == 'Retry');
      expect(retryBtn, isNotNull);
      await engine.invokeCallback(retryBtn!.props['action']);

      final tree2 = engine.renderResolvedTree();
      expect(engine.lastError, isNull);
      expect(_collectTextNodes(tree2), <String>['outer-sibling', 'recovered-ok']);
    });

    test('cannot bypass step limit or timer cap resource guards via ErrorBoundary', () async {
      // 1. Step limit guard (infinite loop)
      final loopEngine = _createEngine(
        '''
import { ErrorBoundary, Text } from "scripting";
function SpinForever() {
  while (true) {}
  return <Text>never</Text>;
}
export default function App() {
  return (
    <ErrorBoundary fallback={<Text>swallowed</Text>}>
      <SpinForever />
    </ErrorBoundary>
  );
}
''',
      );
      addTearDown(loopEngine.dispose);

      await loopEngine.start();
      final loopTree = loopEngine.renderResolvedTree();
      expect(loopTree, isNull);
      expect(loopEngine.lastError, contains('步数超过安全上限'));

      // 2. Timer cap guard (256 max active timers)
      final timerEngine = _createEngine(
        '''
import { ErrorBoundary, Text } from "scripting";
function FloodTimers() {
  for (let i = 0; i < 300; i++) {
    setTimeout(() => {}, 60000);
  }
  return <Text>never</Text>;
}
export default function App() {
  return (
    <ErrorBoundary fallback={<Text>swallowed-timers</Text>}>
      <FloodTimers />
    </ErrorBoundary>
  );
}
''',
      );
      addTearDown(timerEngine.dispose);

      await timerEngine.start();
      final timerTree = timerEngine.renderResolvedTree();
      expect(timerTree, isNull);
      expect(timerEngine.activeTimerCount, ScriptingEngine.maxActiveTimers);
      expect(timerEngine.lastError, contains('活跃定时器数量已达到安全上限'));
    });
  });

  group('memo(Component, areEqual?) performance & correctness', () {
    test('skips child invocation when props are shallowly equal and re-renders when props or custom areEqual change',
        () async {
      final engine = _createEngine(
        '''
import { VStack, Text, Button, memo, useState, useCallback } from "scripting";

export const counts = { shallow: 0, custom: 0 };

const ShallowChild = memo(function ShallowChild({ label, onPing }: { label: string; onPing: () => void }) {
  counts.shallow++;
  return <Text>shallow:{label}</Text>;
});

const CustomChild = memo(
  function CustomChild({ id, meta }: { id: number; meta: string }) {
    counts.custom++;
    return <Text>custom:{id}:{meta}</Text>;
  },
  (prev, next) => prev.id === next.id,
);

export default function App() {
  const [tick, setTick] = useState(0);
  const [label, setLabel] = useState("alpha");
  const [customId, setCustomId] = useState(1);
  const [meta, setMeta] = useState("v1");
  const stablePing = useCallback(() => {}, []);

  return (
    <VStack>
      <Text>tick:{tick}</Text>
      <ShallowChild label={label} onPing={stablePing} />
      <CustomChild id={customId} meta={meta} />
      <Button title="TickOnly" action={() => setTick((n) => n + 1)} />
      <Button title="ChangeLabel" action={() => setLabel("beta")} />
      <Button title="ChangeMetaOnly" action={() => setMeta("v2")} />
      <Button title="ChangeCustomId" action={() => setCustomId(2)} />
    </VStack>
  );
}
''',
      );
      addTearDown(engine.dispose);

      await engine.start();
      var tree = engine.renderResolvedTree();
      final exports = await engine.loadModuleExports();
      final counts = exports['counts'] as Map;

      expect(_collectTextNodes(tree), <String>['tick:0', 'shallow:alpha', 'custom:1:v1']);
      expect(counts['shallow'], 1);
      expect(counts['custom'], 1);

      // 1. Parent unrelated state changes -> both memo children MUST skip!
      await engine.invokeCallback(
        _findFirstNode(tree, (n) => n.tag == 'Button' && n.props['title'] == 'TickOnly')!.props['action'],
      );
      tree = engine.renderResolvedTree();
      expect(_collectTextNodes(tree), <String>['tick:1', 'shallow:alpha', 'custom:1:v1']);
      expect(counts['shallow'], 1);
      expect(counts['custom'], 1);

      // 2. Change ignored prop `meta` on CustomChild -> custom areEqual returns true -> skips!
      await engine.invokeCallback(
        _findFirstNode(tree, (n) => n.tag == 'Button' && n.props['title'] == 'ChangeMetaOnly')!.props['action'],
      );
      tree = engine.renderResolvedTree();
      expect(counts['shallow'], 1);
      expect(counts['custom'], 1);

      // 3. Change `label` -> ShallowChild re-renders, CustomChild still skips!
      await engine.invokeCallback(
        _findFirstNode(tree, (n) => n.tag == 'Button' && n.props['title'] == 'ChangeLabel')!.props['action'],
      );
      tree = engine.renderResolvedTree();
      expect(_collectTextNodes(tree), <String>['tick:1', 'shallow:beta', 'custom:1:v1']);
      expect(counts['shallow'], 2);
      expect(counts['custom'], 1);

      // 4. Change `customId` -> custom areEqual returns false -> CustomChild re-renders (seeing latest meta "v2")!
      await engine.invokeCallback(
        _findFirstNode(tree, (n) => n.tag == 'Button' && n.props['title'] == 'ChangeCustomId')!.props['action'],
      );
      tree = engine.renderResolvedTree();
      expect(_collectTextNodes(tree), <String>['tick:1', 'shallow:beta', 'custom:2:v2']);
      expect(counts['shallow'], 2);
      expect(counts['custom'], 2);
    });

    test('still re-renders memoized components on own/descendant state updates and consumed ThemeProvider changes',
        () async {
      final engine = _createEngine(
        '''
import { VStack, Text, Button, ThemeProvider, useTheme, useState, useEffect, memo } from "scripting";

export const stats = { themedRenders: 0, pureRenders: 0, effectCleanups: 0 };

function InnerCounter() {
  const [n, setN] = useState(0);
  useEffect(() => {
    return () => {
      stats.effectCleanups++;
    };
  }, []);
  return (
    <VStack>
      <Text>inner:{n}</Text>
      <Button title="IncInner" action={() => setN((v) => v + 1)} />
    </VStack>
  );
}

const ThemedMemo = memo(function ThemedMemo({ tag }: { tag: string }) {
  stats.themedRenders++;
  const theme = useTheme();
  return <Text>themed:{tag}:{theme.preset}</Text>;
});

const PureMemoWithChild = memo(function PureMemoWithChild({ tag }: { tag: string }) {
  stats.pureRenders++;
  return (
    <VStack>
      <Text>pure:{tag}</Text>
      <InnerCounter />
    </VStack>
  );
});

export default function App() {
  const [preset, setPreset] = useState("liquidGlass");
  const [tick, setTick] = useState(0);
  return (
    <ThemeProvider preset={preset}>
      <VStack>
        <Text>tick:{tick}</Text>
        <ThemedMemo tag="A" />
        <PureMemoWithChild tag="B" />
        <Button title="Tick" action={() => setTick((v) => v + 1)} />
        <Button title="SwitchTheme" action={() => setPreset("editorial")} />
      </VStack>
    </ThemeProvider>
  );
}
''',
      );
      addTearDown(engine.dispose);

      await engine.start();
      var tree = engine.renderResolvedTree();
      await Future<void>.delayed(Duration.zero);
      final stats = (await engine.loadModuleExports())['stats'] as Map;

      expect(_collectTextNodes(tree), <String>['tick:0', 'themed:A:liquidGlass', 'pure:B', 'inner:0']);
      expect(stats['themedRenders'], 1);
      expect(stats['pureRenders'], 1);
      expect(stats['effectCleanups'], 0);

      // Unrelated parent tick -> both skip, and InnerCounter's useEffect must NOT unmount!
      await engine.invokeCallback(
        _findFirstNode(tree, (n) => n.tag == 'Button' && n.props['title'] == 'Tick')!.props['action'],
      );
      tree = engine.renderResolvedTree();
      await Future<void>.delayed(Duration.zero);
      expect(stats['themedRenders'], 1);
      expect(stats['pureRenders'], 1);
      expect(stats['effectCleanups'], 0);

      // ThemeProvider preset changes -> ThemedMemo re-renders, PureMemoWithChild STILL skips!
      await engine.invokeCallback(
        _findFirstNode(tree, (n) => n.tag == 'Button' && n.props['title'] == 'SwitchTheme')!.props['action'],
      );
      tree = engine.renderResolvedTree();
      await Future<void>.delayed(Duration.zero);
      expect(_collectTextNodes(tree), <String>['tick:1', 'themed:A:editorial', 'pure:B', 'inner:0']);
      expect(stats['themedRenders'], 2);
      expect(stats['pureRenders'], 1);
      expect(stats['effectCleanups'], 0);

      // Descendant InnerCounter updates its own state -> PureMemoWithChild invalidates and updates!
      await engine.invokeCallback(
        _findFirstNode(tree, (n) => n.tag == 'Button' && n.props['title'] == 'IncInner')!.props['action'],
      );
      tree = engine.renderResolvedTree();
      await Future<void>.delayed(Duration.zero);
      expect(_collectTextNodes(tree), <String>['tick:1', 'themed:A:editorial', 'pure:B', 'inner:1']);
      expect(stats['themedRenders'], 2);
      expect(stats['pureRenders'], 2);
      expect(stats['effectCleanups'], 0);
    });

    test('dramatically reduces interpreter steps (>= 70%) for single-row update in a long list', () async {
      final engine = _createEngine(
        '''
import { VStack, Text, Button, memo, useState } from "scripting";

export const bench = { rowRenderCalls: 0 };

const HeavyRow = memo(function HeavyRow({ title, score }: { title: string; score: number }) {
  bench.rowRenderCalls++;
  let acc = score;
  for (let i = 0; i < 20; i++) {
    acc = acc + i;
  }
  return <Text>{title}:{acc}</Text>;
});

export default function App() {
  const [scores, setScores] = useState(() => {
    const arr: number[] = [];
    for (let i = 0; i < 80; i++) arr.push(i);
    return arr;
  });

  const bumpRowZero = () => {
    setScores((prev: number[]) => prev.map((v, idx) => (idx === 0 ? v + 10 : v)));
  };

  return (
    <VStack>
      <Button title="Bump0" action={bumpRowZero} />
      {scores.map((score: number, idx: number) => (
        <HeavyRow key={String(idx)} title={"row-" + idx} score={score} />
      ))}
    </VStack>
  );
}
''',
      );
      addTearDown(engine.dispose);

      await engine.start();
      var tree = engine.renderResolvedTree();
      final fullRenderSteps = engine.lastRenderSteps;
      var exports = await engine.loadModuleExports();
      final bench = exports['bench'] as Map;
      expect(bench['rowRenderCalls'], 80);

      // Update only row 0
      await engine.invokeCallback(
        _findFirstNode(tree, (n) => n.tag == 'Button' && n.props['title'] == 'Bump0')!.props['action'],
      );
      tree = engine.renderResolvedTree();
      final partialRenderSteps = engine.lastRenderSteps;

      // Exactly 1 row re-rendered instead of 80!
      expect(bench['rowRenderCalls'], 81);
      final texts = _collectTextNodes(tree);
      expect(texts.first, 'row-0:200'); // 10 + sum(0..19=190) = 200
      expect(texts[1], 'row-1:191'); // 1 + 190 = 191
      // Interpreter step reduction >= 70%
      expect(partialRenderSteps, lessThan((fullRenderSteps * 0.30).round()));
    });
  });
}
