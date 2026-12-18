export const SCAFFOLD_TEMPLATES = Object.freeze([
  'liquid-glass-tool',
  'liquid-glass-tabs',
  'liquid-glass-dashboard',
  'editorial-notes',
  'ai-copilot',
]);

const PRESET_DEFAULTS = {
  liquidGlass: { surfaceStyle: 'liquidGlass', glassBlur: 20, glassOpacity: 0.76, radiusScale: 1.0, density: 'comfortable', accentColor: '#0A84FF' },
  minimalFlat: { surfaceStyle: 'outlined', glassBlur: 0, glassOpacity: 0.96, radiusScale: 0.85, density: 'comfortable', accentColor: '#2563EB' },
  editorial: { surfaceStyle: 'solid', glassBlur: 0, glassOpacity: 1.0, radiusScale: 0.75, density: 'comfortable', accentColor: '#B85D3B' },
  solidNative: { surfaceStyle: 'solid', glassBlur: 0, glassOpacity: 1.0, radiusScale: 0.9, density: 'comfortable', accentColor: '#007AFF' },
  custom: { surfaceStyle: 'frosted', glassBlur: 16, glassOpacity: 0.82, radiusScale: 1.0, density: 'comfortable', accentColor: '#23635C' },
};

const TEMPLATE_META = {
  'liquid-glass-tool': { name: '快记清单', description: 'iOS 27 液态玻璃效率清单工具', icon: 'checkmark.circle', preset: 'liquidGlass', permissions: ['storage'] },
  'liquid-glass-tabs': { name: '日常舱', description: '多标签悬浮液态玻璃个人应用', icon: 'square.grid.2x2', preset: 'liquidGlass', permissions: ['storage'] },
  'liquid-glass-dashboard': { name: '专注仪表盘', description: '液态玻璃指标与趋势看板', icon: 'chart.bar', preset: 'liquidGlass', permissions: ['storage'] },
  'editorial-notes': { name: '拾页札记', description: '暖纸杂志排版风格随手笔记', icon: 'book.closed', preset: 'editorial', permissions: ['storage'] },
  'ai-copilot': { name: '灵感副驾', description: '结合 GrassBag AI 的无痕助手工具', icon: 'sparkles', preset: 'liquidGlass', permissions: ['storage', 'ai'] },
};

function slugifyId(name, fallback) {
  const ascii = String(name || '').toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '');
  return ascii || fallback;
}

function buildToolSource(title) {
  return `import {
  NavigationStack, HeroCard, Section, VStack, HStack, Text, TextField,
  Button, ForEach, Badge, ContentUnavailableView, useState, Storage,
} from "scripting";

export function addTask(list: { id: string; title: string; done: boolean }[], draft: string) {
  const clean = draft.trim();
  if (!clean) return list;
  return [{ id: String(Date.now()) + "-" + list.length, title: clean, done: false }, ...list];
}

export function toggleTask(list: { id: string; title: string; done: boolean }[], id: string) {
  return list.map((item) => (item.id === id ? { ...item, done: !item.done } : item));
}

export default function App() {
  const [items, setItems] = useState(Storage.get("tasks") || []);
  const [draft, setDraft] = useState("");
  const doneCount = items.filter((i) => i.done).length;

  const commit = (next) => {
    Storage.set("tasks", next);
    setItems(next);
  };

  return (
    <NavigationStack navigationTitle=${JSON.stringify(title)}>
      <VStack spacing={14}>
        <HeroCard title=${JSON.stringify(title)} subtitle={"已完成 " + doneCount + " / " + items.length} icon="checkmark.circle" />
        <Section header="新建事项">
          <TextField title="事项内容" value={draft} onChanged={(text) => setDraft(text)} />
          <Button
            title="添加"
            variant="primary"
            action={() => {
              const next = addTask(items, draft);
              if (next.length === items.length) return;
              commit(next);
              setDraft("");
            }}
          />
        </Section>
        {items.length === 0 ? (
          <ContentUnavailableView icon="tray" title="暂无事项" description="添加第一条待办开始今天的安排" />
        ) : (
          <Section header="清单">
            <ForEach>
              {items.map((item) => (
                <HStack key={item.id} spacing={10}>
                  <Text>{item.title}</Text>
                  <Badge label={item.done ? "已完成" : "进行中"} tone={item.done ? "ok" : "accent"} />
                  <Button title={item.done ? "撤销" : "完成"} variant="secondary" action={() => commit(toggleTask(items, item.id))} />
                </HStack>
              ))}
            </ForEach>
          </Section>
        )}
      </VStack>
    </NavigationStack>
  );
}
`;
}

function buildTabsSource(title) {
  return `import {
  NavigationStack, TabView, Tab, Section, VStack, HStack, Text,
  Toggle, Button, Badge, ForEach, ContentUnavailableView, useState, Storage,
} from "scripting";

export function toggleHabit(habits: { id: string; name: string; checked: boolean }[], id: string) {
  return habits.map((h) => (h.id === id ? { ...h, checked: !h.checked } : h));
}

const DEFAULT_HABITS = [
  { id: "h1", name: "晨间补水", checked: false },
  { id: "h2", name: "阅读 20 分钟", checked: false },
];

export default function App() {
  const [habits, setHabits] = useState(Storage.get("habits") || DEFAULT_HABITS);
  const [compact, setCompact] = useState(Boolean(Storage.get("compact")));
  const checkedCount = habits.filter((h) => h.checked).length;

  const saveHabits = (next) => {
    Storage.set("habits", next);
    setHabits(next);
  };

  return (
    <TabView>
      <Tab title="今日" systemImage="sun.max">
        <NavigationStack navigationTitle=${JSON.stringify(title)}>
          <VStack spacing={14}>
            <Section header="打卡进度">
              <HStack spacing={8}>
                <Text font="headline">今日完成</Text>
                <Badge label={checkedCount + " / " + habits.length} tone="accent" />
              </HStack>
              {habits.length === 0 ? (
                <ContentUnavailableView icon="sparkles" title="暂无习惯" description="请先添加一项每日习惯" />
              ) : (
                <ForEach>
                  {habits.map((h) => (
                    <HStack key={h.id} spacing={10}>
                      <Text>{h.name}</Text>
                      <Button title={h.checked ? "已打卡" : "打卡"} variant={h.checked ? "secondary" : "primary"} action={() => saveHabits(toggleHabit(habits, h.id))} />
                    </HStack>
                  ))}
                </ForEach>
              )}
            </Section>
          </VStack>
        </NavigationStack>
      </Tab>
      <Tab title="偏好" systemImage="slider.horizontal.3">
        <NavigationStack navigationTitle="偏好设置">
          <Section header="显示">
            <Toggle
              title="紧凑排布"
              value={compact}
              onChanged={(v) => {
                Storage.set("compact", v);
                setCompact(v);
              }}
            />
          </Section>
        </NavigationStack>
      </Tab>
    </TabView>
  );
}
`;
}

function buildDashboardSource(title) {
  return `import {
  NavigationStack, MetricGrid, MetricCard, Gauge, Chart, SegmentedControl,
  Section, VStack, HStack, Text, Button, ForEach, useState, Storage,
} from "scripting";

export function calcCompletionRate(done: number, goal: number) {
  if (goal <= 0) return 0;
  return Math.min(100, Math.round((done / goal) * 100));
}

const PERIOD_DATA = {
  week: [{ label: "一", value: 35 }, { label: "二", value: 50 }, { label: "三", value: 45 }, { label: "四", value: 60 }],
  month: [{ label: "W1", value: 180 }, { label: "W2", value: 220 }, { label: "W3", value: 210 }, { label: "W4", value: 260 }],
};

export default function App() {
  const [period, setPeriod] = useState("week");
  const [minutes, setMinutes] = useState(Number(Storage.get("focusMinutes") || 45));
  const goal = 90;
  const rate = calcCompletionRate(minutes, goal);
  const series = PERIOD_DATA[period] || PERIOD_DATA.week;

  return (
    <NavigationStack navigationTitle=${JSON.stringify(title)}>
      <VStack spacing={14}>
        <MetricGrid columns={2}>
          <MetricCard label="今日专注" value={minutes + " 分钟"} delta={"目标 " + goal + "m"} tone="accent" />
          <MetricCard label="完成率" value={rate + "%"} delta={rate >= 100 ? "已达标" : "继续保持"} tone="ok" />
        </MetricGrid>
        <Section header="进度环">
          <Gauge value={rate} min={0} max={100} label="今日目标" />
          <HStack spacing={10}>
            <Button
              title="+15 分钟"
              variant="primary"
              action={() => {
                const next = minutes + 15;
                Storage.set("focusMinutes", next);
                setMinutes(next);
              }}
            />
            <Button
              title="归零"
              variant="secondary"
              action={() => {
                Storage.set("focusMinutes", 0);
                setMinutes(0);
              }}
            />
          </HStack>
        </Section>
        <Section header="趋势">
          <SegmentedControl
            value={period}
            options={[{ label: "本周", value: "week" }, { label: "本月", value: "month" }]}
            onChanged={(v) => setPeriod(v)}
          />
          <Chart type="bar" data={series} />
          <ForEach>
            {series.map((pt) => (
              <HStack key={pt.label} spacing={8}>
                <Text>{pt.label}</Text>
                <Text>{pt.value + " 分钟"}</Text>
              </HStack>
            ))}
          </ForEach>
        </Section>
      </VStack>
    </NavigationStack>
  );
}
`;
}

function buildEditorialNotesSource(title) {
  return `import {
  NavigationStack, SearchBar, Chips, Section, VStack, HStack, Text, TextField,
  Button, Markdown, ForEach, ContentUnavailableView, useState, Storage,
} from "scripting";

export function filterNotes(notes: { id: string; tag: string; body: string }[], query: string, tag: string) {
  const q = query.trim().toLowerCase();
  return notes.filter((n) => (tag === "全部" || n.tag === tag) && (!q || n.body.toLowerCase().includes(q)));
}

export default function App() {
  const [notes, setNotes] = useState(Storage.get("notes") || []);
  const [query, setQuery] = useState("");
  const [tag, setTag] = useState("全部");
  const [draft, setDraft] = useState("");
  const visible = filterNotes(notes, query, tag);

  return (
    <NavigationStack navigationTitle=${JSON.stringify(title)}>
      <VStack spacing={14}>
        <SearchBar value={query} placeholder="检索笔记" onChanged={(v) => setQuery(v)} />
        <Chips options={["全部", "读书", "随想"]} value={tag} onChanged={(v) => setTag(v)} />
        <Section header="写一页">
          <TextField title="内容" value={draft} onChanged={(v) => setDraft(v)} />
          <Button
            title="保存"
            variant="primary"
            action={() => {
              const body = draft.trim();
              if (!body) return;
              const next = [{ id: String(Date.now()), tag: tag === "全部" ? "随想" : tag, body }, ...notes];
              Storage.set("notes", next);
              setNotes(next);
              setDraft("");
            }}
          />
        </Section>
        {visible.length === 0 ? (
          <ContentUnavailableView icon="book.closed" title="还没有记录" description="写下第一段随想，支持 Markdown 排布" />
        ) : (
          <Section header="归档">
            <ForEach>
              {visible.map((item) => (
                <VStack key={item.id} spacing={6}>
                  <HStack spacing={8}>
                    <Text font="caption">{item.tag}</Text>
                  </HStack>
                  <Markdown content={item.body} />
                </VStack>
              ))}
            </ForEach>
          </Section>
        )}
      </VStack>
    </NavigationStack>
  );
}
`;
}

function buildAiCopilotSource(title) {
  return `import {
  NavigationStack, HeroCard, Section, VStack, TextField, Button,
  Markdown, ContentUnavailableView, useState, Storage, GrassBag,
} from "scripting";

export function buildPrompt(topic: string) {
  const clean = topic.trim();
  return clean ? "请用三条简洁要点总结：" + clean : "";
}

export default function App() {
  const [topic, setTopic] = useState("");
  const [answer, setAnswer] = useState(String(Storage.get("lastAnswer") || ""));
  const [loading, setLoading] = useState(false);

  const runAsk = async () => {
    const prompt = buildPrompt(topic);
    if (!prompt || loading) return;
    setLoading(true);
    try {
      const reply = await GrassBag.ai.ask(prompt);
      const text = String(reply || "未返回内容");
      Storage.set("lastAnswer", text);
      setAnswer(text);
    } catch (_err) {
      setAnswer("离线或未授权 AI 权限，已切换为本地草稿提示。");
    } finally {
      setLoading(false);
    }
  };

  return (
    <NavigationStack navigationTitle=${JSON.stringify(title)}>
      <VStack spacing={14}>
        <HeroCard title=${JSON.stringify(title)} subtitle="独立无痕调用 GrassBag AI" icon="sparkles" />
        <Section header="输入主题">
          <TextField title="想梳理的主题" value={topic} onChanged={(v) => setTopic(v)} />
          <Button title={loading ? "生成中..." : "生成要点"} variant="primary" action={runAsk} />
        </Section>
        {answer ? (
          <Section header="结果">
            <Markdown content={answer} />
          </Section>
        ) : (
          <ContentUnavailableView icon="sparkles" title="等待提问" description="输入主题后点击生成，离线时自动优雅降级" />
        )}
      </VStack>
    </NavigationStack>
  );
}
`;
}

function buildSmokeTest(template) {
  if (template === 'liquid-glass-tool') {
    return `import { addTask, toggleTask } from "../index.tsx";

export function runTests() {
  const afterAdd = addTask([], "  整理周报  ");
  const afterBlank = addTask(afterAdd, "   ");
  const afterToggle = toggleTask(afterAdd, afterAdd[0].id);
  const ok = afterAdd.length === 1 && afterAdd[0].title === "整理周报" && afterBlank.length === 1 && afterToggle[0].done === true;
  return { ok, summary: ok ? "任务新增、空白忽略与切换状态通过" : "任务状态断言失败" };
}
`;
  }
  if (template === 'liquid-glass-tabs') {
    return `import { toggleHabit } from "../index.tsx";

export function runTests() {
  const next = toggleHabit([{ id: "h1", name: "补水", checked: false }], "h1");
  const back = toggleHabit(next, "h1");
  const ok = next[0].checked === true && back[0].checked === false;
  return { ok, summary: ok ? "习惯打卡与撤销断言通过" : "习惯状态切换失败" };
}
`;
  }
  if (template === 'liquid-glass-dashboard') {
    return `import { calcCompletionRate } from "../index.tsx";

export function runTests() {
  const ok = calcCompletionRate(45, 90) === 50 && calcCompletionRate(120, 90) === 100 && calcCompletionRate(10, 0) === 0;
  return { ok, summary: ok ? "目标完成率与边界值断言通过" : "完成率计算异常" };
}
`;
  }
  if (template === 'editorial-notes') {
    return `import { filterNotes } from "../index.tsx";

export function runTests() {
  const sample = [
    { id: "1", tag: "读书", body: "液态玻璃设计笔记" },
    { id: "2", tag: "随想", body: "周末徒步计划" },
  ];
  const byTag = filterNotes(sample, "", "读书");
  const byQuery = filterNotes(sample, "徒步", "全部");
  const ok = byTag.length === 1 && byTag[0].id === "1" && byQuery.length === 1 && byQuery[0].id === "2";
  return { ok, summary: ok ? "标签与关键词筛选断言通过" : "筛选逻辑异常" };
}
`;
  }
  return `import { buildPrompt } from "../index.tsx";

export function runTests() {
  const ok = buildPrompt("  发布计划 ").includes("发布计划") && buildPrompt("   ") === "";
  return { ok, summary: ok ? "提示词构建与空输入守卫通过" : "提示词构建异常" };
}
`;
}

function buildSkillFile(appName) {
  return `import { Storage } from "scripting";

export async function runQuickAction(args: { note?: string } = {}) {
  const note = String(args?.note || "").trim();
  const prev = Storage.get("skillLog") || [];
  if (note) {
    const next = [{ text: note, at: Date.now() }, ...prev].slice(0, 20);
    Storage.set("skillLog", next);
    return { ok: true, count: next.length, summary: ${JSON.stringify(appName)} + " 已记录：" + note };
  }
  return { ok: true, count: prev.length, summary: ${JSON.stringify(appName)} + " 当前共 " + prev.length + " 条记录" };
}
`;
}

export function scaffoldMiniAppProject({
  template = 'liquid-glass-tool',
  name,
  description,
  icon,
  themePreset,
  accentColor,
  includeSkill = false,
} = {}) {
  const meta = TEMPLATE_META[template];
  if (!meta) {
    return {
      ok: false,
      error: `未知模板 "${template}"，可选模板：${SCAFFOLD_TEMPLATES.join(', ')}`,
    };
  }
  const preset = themePreset || meta.preset;
  const themeBase = PRESET_DEFAULTS[preset];
  if (!themeBase) {
    return {
      ok: false,
      error: `未知主题预设 "${preset}"，可选预设：${Object.keys(PRESET_DEFAULTS).join(', ')}`,
    };
  }

  const finalName = (typeof name === 'string' && name.trim()) || meta.name;
  const finalDesc = (typeof description === 'string' && description.trim()) || meta.description;
  const finalIcon = (typeof icon === 'string' && icon.trim()) || meta.icon;
  const appId = slugifyId(name, template);
  const entryFile = 'index.tsx';
  const manifest = {
    id: appId,
    name: finalName,
    description: finalDesc,
    icon: finalIcon,
    entryFile,
    schemaVersion: 3,
    permissions: [...meta.permissions],
    theme: {
      preset,
      colorScheme: 'system',
      accentColor: (typeof accentColor === 'string' && accentColor.trim()) || themeBase.accentColor,
      surfaceStyle: themeBase.surfaceStyle,
      glassBlur: themeBase.glassBlur,
      glassOpacity: themeBase.glassOpacity,
      radiusScale: themeBase.radiusScale,
      density: themeBase.density,
      allowUserOverride: true,
    },
  };

  if (includeSkill) {
    manifest.skills = [
      {
        id: 'run_quick_action',
        name: `${finalName}快捷操作`,
        description: `无痕读取或记录 ${finalName} 数据`,
        entry: 'skills.ts',
        handler: 'runQuickAction',
        mode: 'headless',
        parameters: {
          type: 'object',
          properties: { note: { type: 'string', description: '可选记录内容' } },
        },
      },
    ];
  }

  const builders = {
    'liquid-glass-tool': buildToolSource,
    'liquid-glass-tabs': buildTabsSource,
    'liquid-glass-dashboard': buildDashboardSource,
    'editorial-notes': buildEditorialNotesSource,
    'ai-copilot': buildAiCopilotSource,
  };

  const files = {
    'script.json': `${JSON.stringify(manifest, null, 2)}\n`,
    [entryFile]: builders[template](finalName),
    'tests/smoke.test.ts': buildSmokeTest(template),
  };
  if (includeSkill) {
    files['skills.ts'] = buildSkillFile(finalName);
  }

  return {
    ok: true,
    template,
    appId,
    entryFile,
    files,
    recommendedPermissions: [...meta.permissions],
    manifest,
  };
}
