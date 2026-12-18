# 12 条反模式 Do vs Don't

跑 `miniapp_validate({ files, strictDesignAudit: true })` 清零：
1. `DESIGN_NESTED_CARD`: Don't `<Section><Card>` → Do `<Section><LabeledContent>`
2. `JSX_BANNED_HTML`/`DESIGN_BANNED_HTML`: Don't `<div><span><button>` → Do `<HStack><Text><Button>`
3. `PROP_WRONG_EVENT_NAME`/`DOM_EVENT_TARGET`: Don't `onClick`/`onChange={e=>e.target.value}` → Do `action`/`onChanged`
4. `SCRIPTING_UNKNOWN_IMPORT`/`JSX_UNKNOWN_COMPONENT`: Don't `FlatList`/`View`/`TextInput`/`StyleSheet` → Do `<List><ForEach>`/`<VStack>`/`<TextField>`
5. `DESIGN_HEAVY_GLASS_LIST`: Don't `ForEach` 行加 `glassEffect`/`glassBlur` → Do 行平透
6. `DESIGN_OVERSIZED_BUTTON`: Don't `height={64}`/多 `primary` → Do 单屏 1 主 CTA（38–44pt，2–6 字）
7. `DESIGN_HARDCODED_COLOR`: Don't `#000`/`#fff` → Do 继承主题/`useTheme().colors`
8. 暗色泥绿与塑料高光：Don't 主题色铺满暗底、45° 斜杠与脏投影 → Do 中性午夜暗底+点缀
9. 缺 `<ErrorBoundary>`：Don't 裸渲 AI/网络区 → Do `<ErrorBoundary>`+`try/catch` 降级
10. `PERMISSION_UNDECLARED`/`SECURITY_HARDCODED_SECRET`: Don't 漏 `permissions`/写死 `sk-...` → Do 最小声明+`Keychain`
11. `IMPORT_BANNED_PACKAGE`/`SECURITY_FORBIDDEN_DOM`/`SECURITY_FORBIDDEN_EVAL`: Don't `react`/`document.*`/`eval()` → Do `"scripting"`+`Dialog`
12. `TEST_RESULT_FORMAT`/`TEST_CONSOLE_ERROR`: Don't 返 `"true"`/恒真/删断言/`console.clear()` → Do 测边界返布尔/`{ ok, summary }`
