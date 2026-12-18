# 设计系统与主题引擎

## 1. 5 大内置预设
默认 `liquidGlass`（别名 `ios27-liquid-glass`）：零样式即微磨砂、0.5px 细边与中性画布。

| `preset` | `surfaceStyle` | `glassBlur` | `glassOpacity` | `radiusScale` | 场景 |
| --- | --- | --- | --- | --- | --- |
| `liquidGlass` | `liquidGlass` | 20 | 0.76 | 1.0 | 效率工具、仪表盘、多 Tab App |
| `minimalFlat` | `outlined` | 0 | 0.96 | 0.85 | 瑞士平面、高密度列表 |
| `editorial` | `solid` | 0 | 1.0 | 0.75 | 暖纸杂志、笔记、书摘 |
| `solidNative` | `solid` | 0 | 1.0 | 0.9 | 经典实色分组、强可读表单 |
| `custom` | `frosted` | 16 | 0.82 | 1.0 | 品牌定制色 + 自定义调色板 |

## 2. `script.json` `theme` Schema 与限幅
`{"theme":{"preset":"liquidGlass","surfaceStyle":"liquidGlass","colorScheme":"system","accentColor":"#0A84FF","glassBlur":20,"glassOpacity":0.76,"radiusScale":1.0,"typographyScale":1.0,"density":"comfortable","fontFamily":"system","allowUserOverride":true,"background":{"type":"ambientGradient"}}}`
- 枚举：`surfaceStyle`(`liquidGlass|frosted|solid|outlined`)、`colorScheme`(`system|light|dark`)、`density`(`compact|comfortable|spacious`)、`fontFamily`(`system|editorial|mono|rounded`)、`background.type`(`ambientGradient|solid|linearGradient|image`，`imageAsset` 仅包内相对路径)。
- 限幅：`glassBlur` `0..32`、`glassOpacity` `0.35..1.0`、`radiusScale` 推荐 `0.4..1.6`（硬限 `[0.4, 1.8]`）、`typographyScale` `0.85..1.35`、`allowUserOverride` 默认 `true`。
- 配色：`accentColor` 支持 `teal|mist|moss|dusk|amber|graphite|indigo` 或 `#RRGGBB`；可选 `lightPalette`/`darkPalette`，自动保 WCAG AA 4.5:1。暗色恒为中性午夜黑灰，禁泥绿染屏、45° 斜杠高光与脏投影。

## 3. 运行时范式
- `<ThemeProvider preset={p} accentColor="#B85D3B">{children}</ThemeProvider>`：实时切换子树风格。
- `useTheme()`：返回 `{ preset, surfaceStyle, colorScheme, isDark, accentColor, reducedMotion, highContrast, glassTier, density, colors, radius, spacing, glass, typography }`。
- `useReducedMotion()`：返回布尔值，为 `true` 关闭装饰动画。
- `<ErrorBoundary fallback={(err, reset) => ...} onError={...}>`：隔离异常子树，默认兜底 `AlertBanner`，不绕过资源上限。
- `memo(Comp)`：缓存纯展示列表项，配 `ForEach` 稳定 `key` 与 `fontFamily: "monospace"`。
