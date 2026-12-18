# 组件、Hooks 与 19 项宿主能力

全部从 `"scripting"` 命名导入，对齐 `miniapp-validator.js` 与 `scripting_modules.dart`。

## 1. 核心 UI 组件白名单
- **导航**：`Navigation`/`NavigationStack`(`navigationTitle`)/`NavigationSplitView`/`NavigationLink`/`NavigationDestination`/`Toolbar`/`ToolbarItem`/`ToolbarItemGroup`/`TabView`/`Tab`(`title`/`systemImage`)/`BottomSheet`/`Menu`/`GlassEffectContainer`/`Fragment`。
- **布局列表**：`VStack`/`HStack`/`ZStack`/`LazyVStack`/`LazyHStack`/`LazyVGrid`/`Grid`/`GridRow`/`FlowLayout`/`ScrollView`/`GeometryReader`/`List`/`Form`/`Section`(`header`/`footer`)/`Group`/`GroupBox`/`DisclosureGroup`/`LabeledContent`/`ForEach`(必设 `key`)/`ReorderableForEach`/`Spacer`/`Divider`。
- **卡片媒体**：`HeroCard`/`MetricGrid`/`MetricCard`/`Card`/`Badge`/`AlertBanner`/`ToastBanner`/`Toast`/`Skeleton`/`AnimatedNumber`/`KvList`/`RatingStars`/`Timeline`/`Avatar`/`FloatingActionBar`/`AudioPlayerBar`/`MediaCard`/`Text`(`font`/`lineLimit`)/`TimerText`/`DateLabel`/`Label`/`Markdown`/`CodeBlock`/`Mermaid`/`Image`/`AsyncImage`/`SVG`/`SvgView`/`QRImage`/`QrCode`/`TtsBar`。
- **表单交互**：`Button`(`title`/`variant`:`primary|secondary|destructive|ghost`/`action`)/`Link`/`ShareLink`/`Toggle`/`TextField`/`SecureField`/`TextEditor`/`SearchBar`(`value`/`onChanged`)/`Picker`/`SegmentedControl`/`Chips`(`options` 非空)/`Slider`/`Stepper`/`DatePicker`/`ColorPicker`/`ProgressView`/`Gauge`。
- **图表空态**：`Chart`(`type`:`bar|line|area|pie|donut`,`data`)/`Sparkline`/`BarChart`/`LineChart`/`AreaChart`/`PieChart`/`DonutChart`/`HeatMapChart`/`BarMark`/`LineMark`/`AreaMark`/`SectorMark`/`PointMark`/`RuleMark`/`Canvas`/`Table`/`ContentUnavailableView`/`EmptyState`/`EmptyView`。

## 2. Hooks、`style` 与内置垫片
- **Hooks & 容器**：`useState`/`useEffect`/`useLayoutEffect`/`useMemo`/`useCallback`/`useRef`/`useReducer`/`createContext`/`useContext`/`useObservable`/`Observable`/`useTheme`/`useColorScheme`/`useReducedMotion`/`useWindowDimensions`/`useNavigation`/`useDismiss`/`useKeyboardVisible`/`useCancelToken`/`useId`/`ThemeProvider`/`ErrorBoundary`/`memo`/`forwardRef`/`withAnimation`。
- **`style` 白名单**：`padding`/`margin`/`width`/`height`/`minWidth`/`maxWidth`/`minHeight`/`maxHeight`/`flex`/`alignSelf`/`surfaceStyle`/`glassBlur`/`glassOpacity`/`backgroundColor`/`backgroundGradient`/`borderRadius`/`borderWidth`/`borderColor`/`borderLeftWidth`/`opacity`/`shadow`/`color`/`fontSize`/`fontWeight`/`lineHeight`/`letterSpacing`/`textAlign`/`fontFamily`。
- **Node 垫片**：`path`/`url`/`crypto`/`events`/`buffer`/`util`/`assert`/`stream`/`querystring`/`timers`；禁 `react`/`react-native`/npm。

## 3. 19 项宿主权限映射（`script.json` `permissions`）
- **低危默认**：`storage`(`Storage`)、`haptics`(`HapticFeedback`)、`device`(`Device`)、`browser`(`Safari`/`Browser`)、`share`(`ShareSheet`/`ShareLink`)。
- **中危系统**：`network`(`fetch`/`WebSocket`)、`clipboard`(`Clipboard`/`Pasteboard`)、`notifications`(`Notification`)、`files`(`FileManager`/`DocumentPicker`)、`media`(`Photos`/`MediaLibrary`)、`camera`(`Camera`/`QRCode`)、`speech`(`Speech`/`TtsBar`)、`location`(`Location`/`Map`)、`keychain`(`Keychain`)。
- **中危专属**：`ai`(`GrassBag.ai.ask/askJson/stream/summarize/sendToChat/activeModel/listSessions/listModels`、`GrassBag.skills.invoke`、`Assistant`)、`workspace`(`GrassBag.workspace.current/listWorkspaces/listFiles/readFile/getDiffs`)、`host_rpc`(`GrassBag.host.active/list/openSettings/invokeSduiAction`)、`automation`(`GrassBag.cron.list/runNow`)。
- **高危专属**：`phone_control`(`GrassBag.phone.getPermissions/requestPermission/openPermissionSettings/getAdbStatus/execAdbShell`)。
