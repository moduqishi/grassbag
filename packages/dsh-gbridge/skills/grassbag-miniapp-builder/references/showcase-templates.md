# 3 套标杆模板（均通过离线严格校验）

## 1. 澄息 FocusFlow（`liquidGlass` 多 Tab 专注仪表盘）

```json file="script.json"
{"id":"focus-flow","name":"澄息 FocusFlow","entryFile":"index.tsx","permissions":["storage"],"theme":{"preset":"liquidGlass","surfaceStyle":"liquidGlass","colorScheme":"system","accentColor":"#0A84FF","glassBlur":20,"glassOpacity":0.76,"radiusScale":1,"allowUserOverride":true}}
```

```tsx file="index.tsx"
import { NavigationStack, TabView, Tab, MetricGrid, MetricCard, Gauge, Chart, Section, VStack, Text, Button, ForEach, EmptyState, useState, useReducedMotion, memo, Storage } from "scripting";
export function calcRate(m: number, g: number) { return g <= 0 ? 0 : Math.min(100, Math.round((m / g) * 100)); }
const Row = memo(function Row({ t, m }: { t: string; m: number }) { return <Text style={{ fontFamily: "monospace" }}>{t + " " + String(m) + "m"}</Text>; });
export default function App() {
  const [xs, setXs] = useState(Storage.get("f") || []);
  const sum = xs.reduce((a, b) => a + Number(b.m || 0), 0);
  const rate = calcRate(sum, 120);
  return (
    <TabView>
      <Tab title="专注" systemImage="timer">
        <NavigationStack navigationTitle="澄息">
          <VStack spacing={12}>
            <MetricGrid columns={2}>
              <MetricCard label="累计" value={String(sum) + "m"} delta="120m" tone="accent" />
              <MetricCard label="达成" value={String(rate) + "%"} delta="今日" tone="ok" />
            </MetricGrid>
            <Section header="节奏">
              <Gauge value={rate} min={0} max={100} label={useReducedMotion() ? "静默" : "进度"} />
              <Button title="记 25 分" variant="primary" action={() => { const n = [{ id: String(xs.length), t: "专注", m: 25 }, ...xs]; Storage.set("f", n); setXs(n); }} />
            </Section>
            {xs.length === 0 ? <EmptyState icon="timer" title="暂无" description="点记 25 分" /> : (
              <Section header="记录"><ForEach>{xs.map((s) => (
                <Row key={s.id} t={s.t} m={s.m} />
              ))}</ForEach></Section>
            )}
          </VStack>
        </NavigationStack>
      </Tab>
      <Tab title="趋势" systemImage="chart.bar">
        <NavigationStack navigationTitle="趋势"><Section header="周">
          <Chart type="bar" data={[{ label: "一", value: 45 }, { label: "二", value: 75 }]} />
        </Section></NavigationStack>
      </Tab>
    </TabView>
  );
}
```

```ts file="tests/smoke.test.ts"
import { calcRate } from "../index.tsx";
export function runTests() { return calcRate(60, 120) === 50 && calcRate(10, 0) === 0; }
```

## 2. 拾页 InkMemo（`editorial` + `<ThemeProvider>` 换肤）

```json file="script.json"
{"id":"ink-memo","name":"拾页 InkMemo","entryFile":"index.tsx","permissions":["storage"],"theme":{"preset":"editorial","surfaceStyle":"solid","accentColor":"#B85D3B","glassBlur":0,"glassOpacity":1,"radiusScale":0.75,"fontFamily":"editorial"}}
```

```tsx file="index.tsx"
import { NavigationStack, ThemeProvider, Section, VStack, Text, TextField, SegmentedControl, Button, Markdown, ForEach, ContentUnavailableView, useState, useTheme, Storage } from "scripting";
export function filterMemos(xs: { id: string; b: string }[], q: string) { const k = q.trim().toLowerCase(); return xs.filter((m) => !k || m.b.toLowerCase().includes(k)); }
function Hint() { const t = useTheme(); return <Text font="caption" style={{ color: t.colors.textSecondary }}>{t.preset}</Text>; }
export default function App() {
  const [p, setP] = useState(String(Storage.get("p") || "editorial"));
  const [ms, setMs] = useState(Storage.get("m") || []);
  const [d, setD] = useState("");
  return (
    <ThemeProvider preset={p} accentColor={p === "editorial" ? "#B85D3B" : "#0A84FF"}>
      <NavigationStack navigationTitle="拾页">
        <VStack spacing={12}>
          <SegmentedControl value={p} options={[{ label: "暖纸", value: "editorial" }, { label: "玻璃", value: "liquidGlass" }]} onChanged={(v) => { Storage.set("p", v); setP(v); }} />
          <Hint />
          <Section header="记一页">
            <TextField title="内容" value={d} onChanged={(v) => setD(v)} />
            <Button title="收录" variant="primary" action={() => { const b = d.trim(); if (!b) return; const n = [{ id: String(Date.now()), b }, ...ms]; Storage.set("m", n); setMs(n); setD(""); }} />
          </Section>
          {ms.length === 0 ? <ContentUnavailableView icon="book.closed" title="留白" description="写下书摘" /> : (
            <Section header="收录"><ForEach>{ms.map((m) => (
              <Markdown key={m.id} content={m.b} />
            ))}</ForEach></Section>
          )}
        </VStack>
      </NavigationStack>
    </ThemeProvider>
  );
}
```

```ts file="tests/smoke.test.ts"
import { filterMemos } from "../index.tsx";
export function runTests() { return filterMemos([{ id: "1", b: "暖纸" }, { id: "2", b: "玻璃" }], "暖纸").length === 1; }
```

## 3. 脉搏 PulseDeck（`custom` + `GrassBag.workspace`/`ai` + `<ErrorBoundary>`）

```json file="script.json"
{"id":"pulse-deck","name":"脉搏 PulseDeck","entryFile":"index.tsx","permissions":["storage","workspace","ai"],"theme":{"preset":"custom","surfaceStyle":"frosted","accentColor":"#2563EB","glassBlur":16,"glassOpacity":0.82,"radiusScale":1}}
```

```tsx file="index.tsx"
import { NavigationStack, HeroCard, Section, VStack, HStack, Button, Markdown, AlertBanner, ErrorBoundary, EmptyState, useState, Storage, GrassBag } from "scripting";
export function sumDiffs(ds: { added?: number }[]) { return ds.reduce((a, d) => a + Number(d.added || 0), 0); }
export default function App() {
  const ws = GrassBag.workspace.current();
  const [ds, setDs] = useState([]);
  const [sum, setSum] = useState(String(Storage.get("s") || ""));
  const [err, setErr] = useState("");
  const refresh = async () => { setErr(""); try { const l = await GrassBag.workspace.getDiffs(); setDs(Array.isArray(l) ? l : []); } catch (_e) { setErr("离线"); } };
  const ask = async () => { setErr(""); try { const t = String(await GrassBag.ai.ask("概括：" + (ws.name || "项目")) || "暂无"); Storage.set("s", t); setSum(t); } catch (_e) { setErr("AI 离线"); } };
  return (
    <NavigationStack navigationTitle="脉搏">
      <VStack spacing={12}>
        <HeroCard title={ws.name || "工作区"} subtitle={"+" + String(sumDiffs(ds))} icon="waveform.path.ecg" />
        {err ? <AlertBanner title="降级" message={err} tone="warn" /> : null}
        <Section header="巡检">
          <HStack spacing={10}>
            <Button title="刷新" variant="primary" action={refresh} />
            <Button title="AI 摘要" variant="secondary" action={ask} />
          </HStack>
        </Section>
        <ErrorBoundary fallback={() => <AlertBanner title="降级" message="已隔离" tone="warn" />}>
          {sum ? (
            <Section header="简报">
              <Markdown content={sum} />
            </Section>
          ) : (
            <EmptyState icon="sparkles" title="暂无" description="点 AI 摘要" />
          )}
        </ErrorBoundary>
      </VStack>
    </NavigationStack>
  );
}
```

```ts file="tests/smoke.test.ts"
import { sumDiffs } from "../index.tsx";
export function runTests() { return sumDiffs([{ added: 8 }, { added: 2 }]) === 10 && sumDiffs([]) === 0; }
```
