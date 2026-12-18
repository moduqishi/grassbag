# 3 套独立 App 标杆模板（均通过离线严格校验）

## 标杆 1：澄息 FocusFlow（`liquidGlass` 多 Tab 专注仪表盘）

```json file="script.json"
{"id":"focus-flow","name":"澄息 FocusFlow","entryFile":"index.tsx","schemaVersion":3,"permissions":["storage"],"theme":{"preset":"liquidGlass","surfaceStyle":"liquidGlass","colorScheme":"system","accentColor":"#0A84FF","glassBlur":20,"glassOpacity":0.76,"radiusScale":1.0,"density":"comfortable","allowUserOverride":true}}
```

```tsx file="index.tsx"
import { NavigationStack, TabView, Tab, MetricGrid, MetricCard, Gauge, Chart, Section, VStack, HStack, Text, Button, Badge, ForEach, EmptyState, useState, useReducedMotion, memo, Storage } from "scripting";
export function calcRate(m: number, g: number) { return g <= 0 ? 0 : Math.min(100, Math.round((m / g) * 100)); }
const Row = memo(function Row({ tag, mins }: { tag: string; mins: number }) {
  return (
    <HStack spacing={8}>
      <Text lineLimit={1}>{tag}</Text>
      <Badge label={String(mins) + "m"} tone="accent" />
    </HStack>
  );
});
const TREND = [{ label: "一", value: 45 }, { label: "二", value: 75 }, { label: "三", value: 60 }];
export default function App() {
  const [list, setList] = useState(Storage.get("focus") || []);
  const reduced = useReducedMotion();
  const total = list.reduce((a, b) => a + Number(b.mins || 0), 0);
  const rate = calcRate(total, 120);
  const add = () => { const n = [{ id: "s" + String(list.length + 1), tag: "专注", mins: 25 }, ...list]; Storage.set("focus", n); setList(n); };
  return (
    <TabView>
      <Tab title="专注" systemImage="timer">
        <NavigationStack navigationTitle="澄息 FocusFlow">
          <VStack spacing={14}>
            <MetricGrid columns={2}>
              <MetricCard label="累计" value={String(total) + "m"} delta="目标 120m" tone="accent" />
              <MetricCard label="达成" value={String(rate) + "%"} delta="今日" tone="ok" />
            </MetricGrid>
            <Section header="节奏">
              <Gauge value={rate} min={0} max={100} label={reduced ? "静默" : "进度"} />
              <Text style={{ fontFamily: "monospace" }}>{String(total) + " / 120 MIN"}</Text>
              <HStack spacing={10}>
                <Button title="记 25 分" variant="primary" action={add} />
                <Button title="清空" variant="secondary" action={() => { Storage.set("focus", []); setList([]); }} />
              </HStack>
            </Section>
            {list.length === 0 ? (
              <EmptyState icon="timer" title="暂无记录" description="点「记 25 分」开始" />
            ) : (
              <Section header="记录">
                <ForEach>
                  {list.map((s) => (
                    <Row key={s.id} tag={s.tag} mins={s.mins} />
                  ))}
                </ForEach>
              </Section>
            )}
          </VStack>
        </NavigationStack>
      </Tab>
      <Tab title="趋势" systemImage="chart.bar">
        <NavigationStack navigationTitle="趋势">
          <Section header="本周">
            <Chart type="bar" data={TREND} />
          </Section>
        </NavigationStack>
      </Tab>
    </TabView>
  );
}
```

```ts file="tests/smoke.test.ts"
import { calcRate } from "../index.tsx";
export function runTests() { const ok = calcRate(60, 120) === 50 && calcRate(10, 0) === 0; return { ok, summary: ok ? "FocusFlow 通过" : "失败" }; }
```

## 标杆 2：拾页 InkMemo（`editorial` 暖纸 + `<ThemeProvider>` 实时换肤）

```json file="script.json"
{"id":"ink-memo","name":"拾页 InkMemo","entryFile":"index.tsx","schemaVersion":3,"permissions":["storage"],"theme":{"preset":"editorial","surfaceStyle":"solid","colorScheme":"system","accentColor":"#B85D3B","glassBlur":0,"glassOpacity":1.0,"radiusScale":0.75,"density":"comfortable","fontFamily":"editorial","allowUserOverride":true}}
```

```tsx file="index.tsx"
import { NavigationStack, ThemeProvider, Section, VStack, Text, TextField, SearchBar, SegmentedControl, Button, Markdown, ForEach, ContentUnavailableView, useState, useTheme, Storage } from "scripting";
export function filterMemos(xs: { id: string; body: string }[], q: string) { const k = q.trim().toLowerCase(); return xs.filter((m) => !k || m.body.toLowerCase().includes(k)); }
function ThemeHint() { const t = useTheme(); return <Text font="caption" style={{ color: t.colors.textSecondary }}>预设：{t.preset}</Text>; }
export default function App() {
  const [preset, setPreset] = useState(String(Storage.get("ink_p") || "editorial"));
  const [memos, setMemos] = useState(Storage.get("ink_m") || []);
  const [q, setQ] = useState("");
  const [draft, setDraft] = useState("");
  const visible = filterMemos(memos, q);
  return (
    <ThemeProvider preset={preset} accentColor={preset === "editorial" ? "#B85D3B" : "#0A84FF"}>
      <NavigationStack navigationTitle="拾页 InkMemo">
        <VStack spacing={12}>
          <SegmentedControl value={preset} options={[{ label: "暖纸", value: "editorial" }, { label: "玻璃", value: "liquidGlass" }, { label: "平面", value: "minimalFlat" }]} onChanged={(v) => { Storage.set("ink_p", v); setPreset(v); }} />
          <ThemeHint />
          <SearchBar value={q} placeholder="检索" onChanged={(v) => setQ(v)} />
          <Section header="记一页">
            <TextField title="内容" value={draft} onChanged={(v) => setDraft(v)} />
            <Button title="收录" variant="primary" action={() => { const b = draft.trim(); if (!b) return; const n = [{ id: "m" + String(Date.now()), body: b }, ...memos]; Storage.set("ink_m", n); setMemos(n); setDraft(""); }} />
          </Section>
          {visible.length === 0 ? (
            <ContentUnavailableView icon="book.closed" title="纸页留白" description="写下第一段书摘" />
          ) : (
            <Section header="收录">
              <ForEach>
                {visible.map((m) => (
                  <Markdown key={m.id} content={m.body} />
                ))}
              </ForEach>
            </Section>
          )}
        </VStack>
      </NavigationStack>
    </ThemeProvider>
  );
}
```

```ts file="tests/smoke.test.ts"
import { filterMemos } from "../index.tsx";
export function runTests() { const ok = filterMemos([{ id: "1", body: "暖纸" }, { id: "2", body: "玻璃" }], "暖纸").length === 1; return { ok, summary: ok ? "InkMemo 通过" : "失败" }; }
```

## 标杆 3：脉搏 PulseDeck（`custom` + `GrassBag.workspace`/`GrassBag.ai` + `<ErrorBoundary>`）

```json file="script.json"
{"id":"pulse-deck","name":"脉搏 PulseDeck","entryFile":"index.tsx","schemaVersion":3,"permissions":["storage","workspace","ai"],"theme":{"preset":"custom","surfaceStyle":"frosted","colorScheme":"system","accentColor":"#2563EB","glassBlur":16,"glassOpacity":0.82,"radiusScale":1.0,"density":"comfortable","allowUserOverride":true}}
```

```tsx file="index.tsx"
import { NavigationStack, HeroCard, MetricGrid, MetricCard, Section, VStack, HStack, Text, Button, Badge, Markdown, AlertBanner, ErrorBoundary, ForEach, EmptyState, useState, Storage, GrassBag } from "scripting";
export function sumDiffs(ds: { added?: number; removed?: number }[]) { let a = 0, r = 0; for (const d of ds) { a += Number(d.added || 0); r += Number(d.removed || 0); } return { files: ds.length, added: a, removed: r }; }
export default function App() {
  const ws = GrassBag.workspace.current();
  const [diffs, setDiffs] = useState([]);
  const [summary, setSummary] = useState(String(Storage.get("pulse_s") || ""));
  const [notice, setNotice] = useState("");
  const stats = sumDiffs(diffs);
  const refresh = async () => { setNotice(""); try { const l = await GrassBag.workspace.getDiffs(); setDiffs(Array.isArray(l) ? l : []); } catch (_e) { setNotice("工作区离线"); } };
  const ask = async () => { setNotice(""); try { const t = String(await GrassBag.ai.ask("概括变更：" + (diffs.slice(0, 5).map((d) => d.path).join(",") || ws.name)) || "暂无"); Storage.set("pulse_s", t); setSummary(t); } catch (_e) { setNotice("AI 离线，保留本地摘要"); } };
  return (
    <NavigationStack navigationTitle="脉搏 PulseDeck">
      <VStack spacing={14}>
        <HeroCard title={ws.name || "工作区"} subtitle={ws.path || "未绑定"} icon="waveform.path.ecg" />
        <MetricGrid columns={2}>
          <MetricCard label="文件" value={String(stats.files)} delta={"+" + String(stats.added)} tone="accent" />
          <MetricCard label="删行" value={"-" + String(stats.removed)} delta="Diff" tone="warn" />
        </MetricGrid>
        {notice ? <AlertBanner title="离线降级" message={notice} tone="warn" /> : null}
        <Section header="巡检">
          <HStack spacing={10}>
            <Button title="刷新" variant="primary" action={refresh} />
            <Button title="AI 摘要" variant="secondary" action={ask} />
          </HStack>
        </Section>
        <ErrorBoundary fallback={() => <AlertBanner title="降级" message="已隔离异常" tone="warn" />}>
          {summary ? (
            <Section header="简报">
              <Markdown content={summary} />
            </Section>
          ) : (
            <EmptyState icon="sparkles" title="暂无简报" description="点「AI 摘要」" />
          )}
        </ErrorBoundary>
        {diffs.length > 0 ? (
          <Section header="变更">
            <ForEach>
              {diffs.slice(0, 8).map((d) => (
                <HStack key={d.path} spacing={8}>
                  <Text lineLimit={1}>{d.path}</Text>
                  <Badge label={"+" + String(d.added || 0)} tone="accent" />
                </HStack>
              ))}
            </ForEach>
          </Section>
        ) : null}
      </VStack>
    </NavigationStack>
  );
}
```

```ts file="tests/smoke.test.ts"
import { sumDiffs } from "../index.tsx";
export function runTests() { const s = sumDiffs([{ added: 8, removed: 2 }]); const ok = s.files === 1 && s.added === 8 && sumDiffs([]).files === 0; return { ok, summary: ok ? "PulseDeck 通过" : "失败" }; }
```
