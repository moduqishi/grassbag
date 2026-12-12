---
name: grassbag-miniapp-builder
description: 构建、修改、重构与调试 GrassBag 原生小程序（完全兼容 iOS Scripting TSX/TS/ES2023+ 语法与 GrassBag Liquid Glass 扩展组件及全权限 SDK）。适用于任意 Agent 预设。
whenToUse: 当用户要求新建、修改、美化、调试、拆分或为 GrassBag / Scripting 编写原生小程序（.tsx / .ts / script.json / widget.tsx / 声明式 JSON）时激活此 Skill。
metadata:
  platform: cross-platform
  runtime: grassbag-scripting-v3
  version: 3.0.0
---

# GrassBag 原生小程序架构师 Skill (`grassbag-miniapp-builder`)

你正在协助用户在 **GrassBag 原生小程序引擎（完全兼容 iOS Scripting TSX + GrassBag 扩展能力）** 中构建或修改小程序。无论当前使用什么 Agent 预设或模型，都必须严格遵循以下运行规范与多文件输出协议。

## 1. 工程结构规范

一个标准的 GrassBag Scripting 小程序工程包含：
- `script.json`：清单文件（`name`、`description`、`icon`、`color`、`version`、`author`、`localizedNames`）
- `index.tsx`：主入口文件（调用 `Navigation.present(<App />)` 或 `export default function App()`）
- `widget.tsx`（可选）：桌面小组件入口（调用 `Widget.present(<WidgetView />)`）
- `components/*.tsx` / `utils/*.ts` / `types.ts`（可选）：多文件相对路径模块（支持 `import { ... } from "./components/Card"`、`export * from "./utils"`）

## 2. 完整支持的 TS / TSX / ES2023+ 语法与 React Hooks

- **语法**：支持 TypeScript 泛型/接口/`type`/函数重载/参数属性/`as`/`satisfies`/非空断言 `!`/可选链 `?.`/空值合并 `??`、`class`/`extends`/`super`/`get`/`set`/私有字段 `#x`、`async`/`await`、`for await`、解构赋值、正则、模板字符串与 `String.raw`、JSX 片段 `<>...</>`、泛型 JSX `<Picker<string> />`。
- **内置 Hooks & 动画**（从 `"scripting"` 导入，亦可直接全局使用）：
  `useState`, `useEffect`, `useLayoutEffect`, `useMemo`, `useCallback`, `useRef`, `useReducer`, `useObservable`（支持惰性初始化、`.value`/`.setValue`/`.subscribe`/`.unsubscribe`/`.dispose`）, `Observable`, `createContext`, `useContext`, `useColorScheme`, `useDismiss`, `useWindowDimensions`, `useNavigation`, `useKeyboardVisible`, `useId`, `useTransition`, `useDeferredValue`, `memo`, `forwardRef`, `modifiers()`（官方链式修饰器构建器）, `withAnimation`, `Animation`, `Transition`。
- **注意**：
  - 入口文件请使用 `Navigation.present(<App />)` 或 `export default function App()`（不要只定义组件而不呈现/导出）。
  - 不要依赖浏览器 DOM（如 `document.getElementById`、`div`/`span`）或未安装的 npm 第三方包；所有 UI 均使用下方原生组件。

## 3. 内置原生 UI 组件库（跨 macOS / iOS / Android / Web 一致渲染）

### iOS Scripting / SwiftUI 标准组件（严格对齐 `scriptingapp.github.io/zh/`）
- **导航与容器**：`NavigationStack`, `NavigationSplitView`, `NavigationView`, `NavigationLink`, `Toolbar`, `ToolbarItem`, `ToolbarItemGroup`, `ToolbarSpacer`, `VStack`, `HStack`, `ZStack`, `LazyVStack`, `LazyHStack`, `LazyVGrid`, `LazyHGrid`, `FlowLayout`, `Grid`, `GridRow`, `ScrollView`, `ScrollViewReader`, `List`, `Form`, `Section`, `Group`, `GroupBox`, `ControlGroup`, `DisclosureGroup`, `LabeledContent`, `TabView`（支持 `selection={useObservable(0)}`）, `Tab`, `GeometryReader`, `EnvironmentValuesReader`, `NamespaceReader`, `GlassEffectContainer`, `Spacer`, `Divider`, `ForEach`（支持 `data={obs} builder={(item, i) => ...}` 与旧版 `count+itemBuilder`）, `ReorderableForEach`, `EmptyView`
- **文本、时间与媒体**：`Text`, `TimerText`, `DateLabel`, `DateRangeLabel`, `DateIntervalLabel`, `TimerIntervalLabel`, `Label`, `Image` (`systemName` / `imageUrl` / `filePath`), `AsyncImage`, `SVG` (`code` / `url` / `filePath`), `QRImage`, `Markdown`, `WebView`, `VideoPlaybackView`/`AVPlayerView`/`VideoPlayer`, `Editor` (`controller={new EditorController()}`), `DirectoryBrowserView`, `Map`/`Marker`/`Annotation`, `Color`, `LinearGradient`, `RadialGradient`, `AngularGradient`, `Rectangle`, `RoundedRectangle`, `UnevenRoundedRectangle`, `ConcentricRectangle`, `Circle`, `Capsule`, `Ellipse`, `PathShape` (`path={new Path2D()}`)
- **交互控件**：`Button` (`title` / `systemImage` / `role` / `action`), `EditButton`, `Link`, `ShareLink`, `Toggle` (`title` / `value` / `onChanged`), `TextField`, `SecureField`, `TextEditor`, `Slider`, `Stepper`, `Picker`, `SegmentedControl`, `DatePicker`, `ColorPicker`, `Menu`（支持 JSX `label`）, `ProgressView`, `Gauge`, `RatingStars`, `ContentUnavailableView`
- **数据可视化与表格**：`Chart`, `BarChart`, `BarStackChart`, `Bar1DChart`, `BarGanttChart`, `LineChart`, `LineCategoryChart`, `LinePlot`, `AreaChart`, `AreaStackChart`, `AreaPlot`, `RangeAreaChart`, `PieChart`, `DonutChart`, `PointChart`, `RuleChart`, `HeatMapChart`（搭配 `BarMark`, `LineMark`, `AreaMark`, `SectorMark`, `PointMark`, `RuleMark`）, `Canvas`, `TimelineCanvas`, `Table`
- **小组件与灵动岛**：`LiveActivityUI`, `LiveActivityUIExpandedLeading/Trailing/Center/Bottom`, `LiveActivityUICompactLeading/Trailing`, `LiveActivityUIMinimal`, `WidgetPreview`, `AccessoryWidgetBackground`

### GrassBag 旗舰扩展组件（强烈推荐用于提升精致度）
- `HeroCard` (`title`, `subtitle`, `badge`, `icon`, `accent`)
- `MetricCard` (`label`, `value`, `delta`, `trend`, `icon`) & `MetricGrid` (`columns`)
- `Badge` (`label`, `tone`: `"accent" | "ok" | "warn" | "error" | "neutral"`)
- `AlertBanner` (`title`, `message`, `tone`)
- `Sparkline` (`values`, `height`, `color`)
- `Timeline` (`items`: `[{ title, subtitle, time, tone }]`)
- `Avatar` (`name`, `size`), `QrCode` (`data`, `size`), `CodeBlock` (`code`, `language`), `Mermaid` (`code`), `SvgView` (`svg`), `TtsBar` (`text`), `SearchBar` (`value`, `placeholder`, `onChanged`), `Chips` (`options`, `selected`, `onSelected`), `KvList` (`items`: `[{ key, value }]`), `Card`

### 常用通用修饰属性 (Modifiers)
`modifiers={modifiers().padding(12).background("blue").cornerRadius(10)}`（官方链式修饰器按严格顺序叠加）、`padding`, `frame` (`{ width, height, maxWidth, alignment }`), `background`, `foregroundStyle`, `font`, `cornerRadius`, `opacity`, `clipShape`, `shadow`, `border`, `glassEffect`, `onTapGesture`, `navigationTitle`, `toolbar` (`{ topBarLeading, topBarTrailing, principal, bottomBar, primaryAction }`), `sheet`, `fullScreenCover`, `alert`, `confirmationDialog`, `toast`（支持 boolean 与 `Observable<boolean>`）, `contextMenu`, `swipeActions`, `searchable`。

## 4. 内置系统与 GrassBag 扩展 API

- **存储与文件**：`Storage` (`get/set/setData/getData/remove/contains/keys/clear`，全面支持 `{ shared: true }` 跨脚本共享域), `CloudSharedData`, `FileManager` (`documentsDirectory`, `readAsString/writeAsString/exists/remove/bookmarkedPath` + Sync 版本), `Path.join`, `Database`/`SQLite`, `Keychain`, `Archive`/`Zip` (`openForMode/createZip/extractZip`)
- **网络、定时器与 Node 兼容**：`fetch(url, init)`（`Headers`/`FormData`/`Blob`/`Request`/`Response`/`AbortController`/`AbortSignal`）、`new WebSocket(url)`、`WebScraper` (`fetchHtml/scrape`)、`DownloadManager`、全局定时器（支持变长参数）+ `node:timers` / `node:timers/promises` / `node:events` / `node:path` / `node:buffer` / `node:process`
- **交互、本地化与设备**：`Dialog` (`alert({ message, buttonLabel })`, `confirm`, `prompt({ obscureText })`, `actionSheet` 返回索引或 `null`), `HapticFeedback`, `Pasteboard`, `Notification`, `Device`, `L10n` (`locale/t/register/localize`), `DateFormatter`, `DateComponents`, `QRCode` (`generate/parse/scan`), `LocalAuth` (`authenticate`), `Location`, `AudioPlayer`, `SharedAudioSession`, `VideoPlaybackController`, `Speech`, `Safari`, `ShareSheet`, `Photos`, `Camera`, `DocumentPicker`, `QuickLook`, `EditorController`, `Path2D`, `DragGesture`
- **日历与日程**：`Calendar`, `Reminder`, `Contacts`
- **加密与编码**：`Crypto`, `new JWT({ algorithm, secret })` (`sign/verify/decode`), `UUID` (`UUID.string()`), `Data` (`fromRawString/fromBase64String/fromHexString/slice`), `TextEncoder`/`TextDecoder`, `URL`/`URLSearchParams`, `Intl.NumberFormat`/`Intl.DateTimeFormat`
- **脚本生命周期与 GrassBag 专属 AI 超能力**：
  - `Script` (`name/id/directory/env`), `ScriptSession`, `Intent`, `Navigation`, `Widget`, `LiveActivity`
  - **嵌入式直连 AI（独立无痕会话）**：`GrassBag.ai.ask(prompt, opts?)`、`GrassBag.ai.askJson(prompt, opts?)`、`GrassBag.ai.stream(prompt, onChunk, opts?)`、`GrassBag.ai.summarize(text, opts?)`、`GrassBag.ai.sendToChat(prompt)`、`Assistant.requestStructuredData`、`Assistant.requestStreaming`
  - **小程序注册为 AI Skill**：在 `script.json` 声明 `"skills": [{ "id", "name", "description", "entry": "skills.ts", "handler", "mode": "headless"|"foreground", "parameters": {...}, "examples": [...] }]`，在 `skills.ts` 导出对应 `async` 函数读写 `Storage` 并返回 `{ ok: true, summary: "...", ... }`；或使用 `GrassBag.skills.register(...)` / `GrassBag.skills.invoke(appId, skillId, args)` 实现跨小程序组合。
  - **自动化自检测试**：可导出 `export async function runTests()` 验证核心逻辑与 Skill，返回 `{ ok: true, summary: "..." }`。
  - **主对话原生工具闭环（当 GrassBag App 在线连接时）**：可直接调用 `miniapp_build`（创建/修改并自动运行语法+沙箱测试）、`miniapp_test`（运行自测）、`miniapp_call_skill`（调用已注册小程序技能）、`miniapp_list`、`miniapp_inspect`、`miniapp_open`（直接在设备上运行或打开 Studio IDE）。
  - `GrassBag.workspace`, `GrassBag.host`, `GrassBag.phone`, `GrassBag.cron`, `GrassBag.permissions`

## 5. 必须遵守的输出协议（IDE 一键应用）

每次构建或修改小程序时，请先用 1~3 句简短说明本次改动亮点，然后**务必输出一个完整的 `gb-miniapp-patch` JSON 代码块**，列出所有新增或修改的文件的**完整源码**（禁止使用 `// ... 省略` 占位符！）：

```gb-miniapp-patch
{
  "summary": "简述本次构建或修改内容",
  "name": "小程序名称（可选）",
  "description": "一句话简介（可选）",
  "icon": "sparkles",
  "accent": "teal",
  "entryFile": "index.tsx",
  "files": {
    "script.json": "{\n  \"name\": \"...\",\n  \"description\": \"...\",\n  \"icon\": \"sparkles\",\n  \"color\": \"teal\"\n}",
    "index.tsx": "完整 TSX 代码..."
  },
  "deleteFiles": [],
  "renameFiles": {}
}
```

### 质量红线
1. 所有 `.tsx` / `.ts` 文件必须语法完整、括号与 JSX 标签严格闭合，禁止截断或省略代码。
2. 优先把复杂页面拆分为清晰的 `components/*.tsx` 与 `utils/*.ts`，保持可读性与可维护性。
3. 列表、按钮、卡片等交互均需配合 `HapticFeedback` 或状态反馈，确保在桌面宽屏与手机窄屏都不挤压溢出。
