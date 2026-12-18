# 12 条高频反模式 Do vs Don't

写完必跑 `miniapp_validate({ files, strictDesignAudit: true })` 清零以下 12 类问题：

1. **盒子套盒子（`DESIGN_NESTED_CARD`）**：Don't `<Section><Card>...</Card></Section>` → Do `<Section header="概览"><LabeledContent label="今日"><Text>4</Text></LabeledContent></Section>`
2. **HTML 标签（`JSX_BANNED_HTML`/`DESIGN_BANNED_HTML`）**：Don't `<div><span>题</span><button>点</button></div>` → Do `<HStack><Text>题</Text><Button title="点" action={fn} /></HStack>`
3. **DOM 事件与 `event.target.value`（`PROP_WRONG_EVENT_NAME`/`DOM_EVENT_TARGET`）**：Don't `onClick` / `onChange={e => set(e.target.value)}` → Do `action={save}` / `onChanged={(t) => set(t)}`
4. **RN 组件（`SCRIPTING_UNKNOWN_IMPORT`/`JSX_UNKNOWN_COMPONENT`）**：Don't `FlatList`/`View`/`TextInput`/`TouchableOpacity`/`StyleSheet` → Do `<List><ForEach>`、`<VStack>`、`<TextField>`、`<Button>`
5. **列表循环模糊（`DESIGN_HEAVY_GLASS_LIST`）**：Don't `ForEach` 行加 `glassEffect`/`glassBlur` → Do 列表行平透，仅外层或悬浮栏用玻璃
6. **肥厚按钮/多主 CTA（`DESIGN_OVERSIZED_BUTTON`）**：Don't `height={64}` 或多个 `variant="primary"` → Do 单屏 1 个主 CTA（38–44pt，2–6 字），其余 `secondary`
7. **硬编码纯黑白（`DESIGN_HARDCODED_COLOR`）**：Don't `backgroundColor: "#000"`/`"#fff"` → Do 省略背景继承主题或取 `useTheme().colors`
8. **暗色泥绿染屏与塑料高光**：Don't 主题色铺满暗底成泥绿、45° 白蓝斜杠、硬白框塑料按钮与脏投影 → Do 中性午夜黑灰暗底 + 主题色克制点缀
9. **缺 `<ErrorBoundary>` 无降级**：Don't 直接渲染 AI/网络区不捕错 → Do `<ErrorBoundary fallback={...}>` + `try/catch` 本地降级
10. **漏权限/硬编码密钥（`PERMISSION_UNDECLARED`/`SECURITY_HARDCODED_SECRET`）**：Don't 调 `fetch`/`GrassBag.ai`/`GrassBag.workspace` 漏 `permissions` 或写死 `sk-...` → Do 最小声明 + `Keychain`
11. **禁包/DOM/`eval`（`IMPORT_BANNED_PACKAGE`/`SECURITY_FORBIDDEN_DOM`/`SECURITY_FORBIDDEN_EVAL`）**：Don't `import React`、`document.*`、`window.alert`、`eval()` → Do 全部 `from "scripting"` + `Dialog`
12. **假测试与错返回（`TEST_RESULT_FORMAT`/`TEST_CONSOLE_ERROR`）**：Don't `return "true"`、恒真 `return true`、删断言或 `console.clear()` → Do 导出纯函数测边界，返回布尔或 `{ ok, summary }`
