import 'scripting_parser.dart';

/// The interpreter, importer and studio must resolve exactly the same virtual
/// files. No filesystem, package manager or network lookup is allowed here.
bool isSafeScriptingPath(String path) =>
    path.isNotEmpty &&
    path.length <= 1024 &&
    !RegExp(r'[:\\\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]').hasMatch(path) &&
    path.split('/').every((p) => p.isNotEmpty && p != '.' && p != '..');

bool isScriptModule(String path) {
  final key = path.toLowerCase();
  return !key.endsWith('.d.ts') && RegExp(r'\.(?:[jt]sx?|[mc]js)$').hasMatch(key);
}

String? resolveScriptingModule(String specifier, String from, Map<String, String> files) {
  final name = specifier.trim();
  final parts = name.startsWith('./') || name.startsWith('../')
      ? (from.split('/')..removeLast())
      : <String>[];
  if (name.isEmpty || name.startsWith('/') || name.contains(r'\') || name.contains(':')) {
    return null;
  }
  for (final part in name.split('/')) {
    if (part.isEmpty || part == '.') continue;
    if (part == '..') {
      if (parts.isEmpty) return null;
      parts.removeLast();
    } else {
      parts.add(part);
    }
  }
  final path = parts.join('/');
  if (path.isNotEmpty && !isSafeScriptingPath(path)) return null;
  if (files.containsKey(path)) return path;
  // TS sources often use the .js name that tsc would emit. Prefer an exact JS
  // match if present, then try the TypeScript counterpart.
  if (path.endsWith('.js') || path.endsWith('.jsx')) {
    final base = path.substring(0, path.lastIndexOf('.'));
    for (final extension in ['ts', 'tsx']) {
      if (files.containsKey('$base.$extension')) return '$base.$extension';
    }
  }
  const extensions = ['tsx', 'ts', 'jsx', 'js', 'mjs', 'cjs', 'json'];
  for (final base in [if (path.isNotEmpty) path, path.isEmpty ? 'index' : '$path/index']) {
    for (final extension in extensions) {
      if (files.containsKey('$base.$extension')) return '$base.$extension';
    }
  }
  return null;
}

bool isScriptingBuiltin(String spec) =>
    spec == 'scripting' ||
    spec.startsWith('scripting/') ||
    spec == 'react' ||
    spec.startsWith('react/') ||
    spec == 'grassbag' ||
    spec == '@grassbag/scripting';

/// Authoritative static symbol catalog for built-in hooks, context/boundary/memo
/// runtime primitives, constructors and namespace constants exported by `"scripting"`.
const Set<String> kScriptingBuiltinRuntimeSymbols = <String>{
  // React / Scripting Hooks & Context / Theme / Boundary / Performance primitives
  'useState',
  'useEffect',
  'useLayoutEffect',
  'useMemo',
  'useCallback',
  'useRef',
  'useReducer',
  'createContext',
  'useContext',
  'useObservable',
  'Observable',
  'useColorScheme',
  'useTheme',
  'useReducedMotion',
  'ThemeProvider',
  'ErrorBoundary',
  'memo',
  'forwardRef',
  'Fragment',
  'useDismiss',
  'useWindowDimensions',
  'useNavigation',
  'useKeyboardVisible',
  'useEffectEvent',
  'useSelector',
  'useCancelToken',
  'useAgentResponse',
  'useId',
  'useTransition',
  'useDeferredValue',
  'useImperativeHandle',
  'useSyncExternalStore',
  // Cancellation, Streams & Web-compatible constructors
  'CancelToken',
  'CancelError',
  'AbortEvent',
  'AbortController',
  'AbortSignal',
  'Headers',
  'Map',
  'gradient',
  'React',
  'ReadableStream',
  'ReadableStreamDefaultController',
  'ReadableStreamDefaultReader',
  'WritableStream',
  'WritableStreamDefaultController',
  'WritableStreamDefaultWriter',
  'TransformStream',
  'TransformStreamDefaultController',
  // Modifiers, Animation, Gestures & Style enums
  'ViewModifiers',
  'modifiers',
  'RotateGesture',
  'ChartGesture',
  'ChartPlotProxy',
  'ChartPlotStyle',
  'GestureInfo',
  'AppEventListenerManager',
  'AppIntentProtocol',
  'AlarmLiveActivity',
  'CanvasGradient',
  'CanvasPattern',
  'CanvasRenderingContext',
  'TextMetrics',
  'IntentValue',
  'IntentTextValue',
  'IntentAttributedTextValue',
  'IntentJsonValue',
  'IntentURLValue',
  'IntentFileValue',
  'IntentFileURLValue',
  'IntentImageValue',
  'IntentViewValue',
  'IntentRequestConfirmationValue',
  'IntentSnippetIntentValue',
  'withAnimation',
  'Animation',
  'Transition',
  'ButtonStyle',
  'PickerStyle',
  'ListStyle',
  'DatePickerStyle',
  'DatePickerComponents',
  'ControlGroupStyle',
  'Visibility',
  'NavigationSplitViewVisibility',
  'NavigationSplitViewColumn',
  'ChartMarkStackingMethod',
  'PIPStatus',
  'Font',
  'Point',
  'MapCoordinate',
  'MapRegion',
};

/// Authoritative static symbol catalog for JSX UI primitive tag names exported
/// by `"scripting"`. Shared between static analysis and [ScriptingEngine].
const Set<String> kScriptingBuiltinUiTagNames = <String>{
  'Navigation',
  'NavigationStack',
  'NavigationSplitView',
  'NavigationView',
  'NavigationLink',
  'NavigationDestination',
  'Toolbar',
  'ToolbarItem',
  'ToolbarItemGroup',
  'ToolbarSpacer',
  'DefaultToolbarItem',
  'VStack',
  'HStack',
  'ZStack',
  'LazyVStack',
  'LazyHStack',
  'LazyVGrid',
  'LazyHGrid',
  'FlowLayout',
  'Grid',
  'GridRow',
  'GeometryReader',
  'ScrollViewReader',
  'EnvironmentValuesReader',
  'NamespaceReader',
  'GlassEffectContainer',
  'ArrangementView',
  'AccessoryWidgetBackground',
  'ExternalDisplayContent',
  'ScrollView',
  'List',
  'Form',
  'Section',
  'Group',
  'GroupBox',
  'ControlGroup',
  'DisclosureGroup',
  'LabeledContent',
  'TabView',
  'Tab',
  'TabSection',
  'Text',
  'TimerText',
  'DateLabel',
  'DateRangeLabel',
  'DateIntervalLabel',
  'TimerIntervalLabel',
  'Label',
  'Image',
  'AsyncImage',
  'SVG',
  'QRImage',
  'LivePhotoView',
  'LiveTextView',
  'Color',
  'LinearGradient',
  'RadialGradient',
  'AngularGradient',
  'Button',
  'EditButton',
  'Link',
  'ShareLink',
  'Toggle',
  'TextField',
  'SecureField',
  'TextEditor',
  'Editor',
  'Slider',
  'Stepper',
  'Picker',
  'SegmentedControl',
  'DatePicker',
  'ColorPicker',
  'ProgressView',
  'Gauge',
  'Spacer',
  'Divider',
  'Menu',
  'ContentUnavailableView',
  'DirectoryBrowserView',
  'Markdown',
  'WebView',
  'VideoPlaybackView',
  'VideoPlaybackPlayer',
  'AVPlayerView',
  'VideoPlayer',
  'VideoPreviewView',
  'CaptureVideoPreviewView',
  'VideoRecorderPreviewView',
  'SampleBufferView',
  'AirPlayRoutePicker',
  'AudioUnitView',
  'RealityView',
  'Chart',
  'BarChart',
  'BarStackChart',
  'Bar1DChart',
  'BarGanttChart',
  'LineChart',
  'LineCategoryChart',
  'LinePlot',
  'AreaChart',
  'AreaStackChart',
  'AreaPlot',
  'RangeAreaChart',
  'PieChart',
  'DonutChart',
  'PointChart',
  'PointCategoryChart',
  'Point1DChart',
  'RuleChart',
  'RuleLineForLabelChart',
  'RuleLineForValueChart',
  'RectChart',
  'RectAreaChart',
  'HeatMapChart',
  'BarMark',
  'LineMark',
  'AreaMark',
  'SectorMark',
  'PointMark',
  'RuleMark',
  'ChartOverlay',
  'AnimatedImage',
  'AnimatedGif',
  'AnimatedFrames',
  'MultiPicker',
  'MultiColumnsPicker',
  'ControlWidgetButton',
  'ControlWidgetToggle',
  'Canvas',
  'TimelineCanvas',
  'Table',
  'Shape',
  'PathShape',
  'CustomShape',
  'Rectangle',
  'RoundedRectangle',
  'UnevenRoundedRectangle',
  'ConcentricRectangle',
  'Circle',
  'Capsule',
  'Ellipse',
  'ForEach',
  'ReorderableForEach',
  'EmptyView',
  'Marker',
  'Annotation',
  'MapCircle',
  'MapPolyline',
  'MapPolygon',
  'MapReader',
  'MapCompass',
  'MapScaleView',
  'MapPitchToggle',
  'MapUserLocationButton',
  'LookAroundPreview',
  'LiveActivityUI',
  'LiveActivityUIExpandedLeading',
  'LiveActivityUIExpandedTrailing',
  'LiveActivityUIExpandedCenter',
  'LiveActivityUIExpandedBottom',
  'LiveActivityUICompactLeading',
  'LiveActivityUICompactTrailing',
  'LiveActivityUIMinimal',
  'WidgetPreview',
  'RatingStars',
  // GrassBag flagship extended UI components
  'HeroCard',
  'MetricCard',
  'MetricGrid',
  'Badge',
  'AlertBanner',
  'Sparkline',
  'Timeline',
  'Avatar',
  'QrCode',
  'CodeBlock',
  'Mermaid',
  'SvgView',
  'TtsBar',
  'SearchBar',
  'Chips',
  'KvList',
  'Card',
};

/// Combined authoritative static symbol set exported by the built-in `"scripting"` module.
final Set<String> kScriptingBuiltinExports = Set<String>.unmodifiable(<String>{
  ...kScriptingBuiltinRuntimeSymbols,
  ...kScriptingBuiltinUiTagNames,
});

/// Returns true when [symbol] is part of the authoritative `"scripting"` built-in export table.
bool isScriptingBuiltinExport(String symbol) => kScriptingBuiltinExports.contains(symbol);

typedef ScriptDependencyIssue = ({int line, int column, String message, bool missing});

/// Walk parsed value imports / barrel re-exports; type-only clauses and
/// commented-out imports are not runtime dependencies. Dynamic import remains
/// a runtime concern, and a resolved symbol is not proof of platform parity.
Iterable<ScriptDependencyIssue> scriptingDependencyIssues(
  ScProgram program,
  String path,
  Map<String, String> files,
) sync* {
  const nodeAliases = {
    'process',
    'path',
    'url',
    'crypto',
    'events',
    'buffer',
    'util',
    'fs',
    'fs/promises',
    'os',
    'querystring',
    'assert',
    'stream',
    'string_decoder',
    'http',
    'https',
    'zlib',
    'vm',
    'module',
    'net',
    'tls',
    'timers',
    'timers/promises'
  };
  final src = files[path] ?? '';
  var cursor = 0, line = 1, column = 1;
  for (final statement in program.body) {
    final dep = switch (statement) {
      ScImportDecl(:final source, :final offset) => (source, offset),
      ScExportNamedDecl(:final source, :final offset) => (source, offset),
      ScExportAllDecl(:final source, :final offset) => (source, offset),
      _ => null,
    };
    if (dep == null || dep.$1 == null) continue;
    final name = dep.$1!.trim();
    if (isScriptingBuiltin(name)) continue;
    final node = name.startsWith('node:') ? name.substring(5) : name;
    String message;
    final missing = !nodeAliases.contains(node);
    if (!missing) {
      if (!{'net', 'tls', 'vm', 'module'}.contains(node)) continue;
      message = '“$name” 仅提供兼容占位，不能保证系统功能可用。';
    } else {
      if (resolveScriptingModule(name, path, files) != null) continue;
      final safe = name.startsWith('https:') || name.startsWith('http:') ? '远程模块' : name;
      final reason = name.startsWith('.') ? '无法解析相对模块' : '找不到依赖';
      message = '$reason “$safe”。请将模块加入包内并使用相对路径，不会自动下载。';
    }
    while (cursor < dep.$2 && cursor < src.length) {
      if (src.codeUnitAt(cursor++) == 10) {
        line++;
        column = 1;
      } else {
        column++;
      }
    }
    yield (line: line, column: column, message: message, missing: missing);
  }
}
