# 组件、Hooks 与 19 项宿主能力

全部 `from "scripting"` 导入，对齐 `miniapp-validator.js` 与 `scripting_modules.dart`。

## 组件与 Hooks
- 导航：`Navigation`/`NavigationStack`/`NavigationLink`/`Toolbar`/`ToolbarItem`/`TabView`/`Tab`/`BottomSheet`/`Menu`/`Fragment`
- 布局：`VStack`/`HStack`/`ZStack`/`LazyVStack`/`LazyHStack`/`LazyVGrid`/`Grid`/`ScrollView`/`List`/`Form`/`Section`/`Group`/`GroupBox`/`LabeledContent`/`ForEach`(`key`)/`Spacer`/`Divider`
- 卡片媒体：`HeroCard`/`MetricGrid`/`MetricCard`/`Card`/`Badge`/`AlertBanner`/`ToastBanner`/`Skeleton`/`KvList`/`Timeline`/`Avatar`/`Text`/`Label`/`Markdown`/`CodeBlock`/`Image`/`SVG`/`QRImage`
- 表单：`Button`(`title`/`variant`/`action`)/`Link`/`Toggle`/`TextField`/`SecureField`/`TextEditor`/`SearchBar`(`value`/`onChanged`)/`Picker`/`SegmentedControl`/`Chips`/`Slider`/`Stepper`/`DatePicker`/`ProgressView`/`Gauge`
- 图表空态：`Chart`(`bar|line|area|pie|donut`)/`Sparkline`/`Canvas`/`Table`/`ContentUnavailableView`/`EmptyState`
- Hooks/容器：`useState`/`useEffect`/`useMemo`/`useCallback`/`useRef`/`useReducer`/`createContext`/`useContext`/`useTheme`/`useColorScheme`/`useReducedMotion`/`useWindowDimensions`/`useNavigation`/`ThemeProvider`/`ErrorBoundary`/`memo`/`withAnimation`
- `style`：`padding`/`margin`/`width`/`height`/`flex`/`alignSelf`/`surfaceStyle`/`glassBlur`/`glassOpacity`/`backgroundColor`/`borderRadius`/`borderWidth`/`borderColor`/`opacity`/`shadow`/`color`/`fontSize`/`fontWeight`/`textAlign`/`fontFamily`
- Node 垫片：`path`/`url`/`crypto`/`events`/`buffer`/`util`/`assert`/`stream`/`timers`；禁 `react`/`react-native`/npm

## 19 项宿主权限（`script.json` `permissions`）
- 低危默认：`storage`(`Storage`)、`haptics`(`HapticFeedback`)、`device`(`Device`)、`browser`(`Safari`)、`share`(`ShareSheet`)
- 中危系统：`network`(`fetch`/`WebSocket`)、`clipboard`(`Clipboard`)、`notifications`(`Notification`)、`files`(`FileManager`/`DocumentPicker`)、`media`(`Photos`)、`camera`(`Camera`/`QRCode`)、`speech`(`Speech`/`TtsBar`)、`location`(`Location`/`Map`)、`keychain`(`Keychain`)
- 中危专属：`ai`(`GrassBag.ai`/`GrassBag.skills.invoke`/`Assistant`)、`workspace`(`GrassBag.workspace`)、`host_rpc`(`GrassBag.host`)、`automation`(`GrassBag.cron`)
- 高危专属：`phone_control`(`GrassBag.phone`)
