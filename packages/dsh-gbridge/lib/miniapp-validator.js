export const THEME_PRESETS = new Set([
  'liquidGlass', 'ios27-liquid-glass', 'minimalFlat', 'editorial', 'solidNative', 'custom',
]);
export const SURFACE_STYLES = new Set(['liquidGlass', 'frosted', 'solid', 'outlined']);
const COLOR_SCHEMES = new Set(['system', 'light', 'dark']);
const DENSITIES = new Set(['compact', 'comfortable', 'spacious']);
const BG_TYPES = new Set(['ambientGradient', 'solid', 'linearGradient', 'image']);
const UNSAFE_PATH_RE = /[:\\\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]/;
const SCRIPT_EXT_RE = /\.(?:[jt]sx?|[mc]js)$/i;

// Authoritative JSX tags from scripting_widget_renderer.dart + M1-B/M2-D roadmap components
export const JSX_COMPONENT_WHITELIST = new Set((
  'Navigation NavigationStack NavigationSplitView NavigationView NavigationLink NavigationDestination ' +
  'Toolbar ToolbarItem ToolbarItemGroup ToolbarSpacer DefaultToolbarItem Group GroupBox ControlGroup ' +
  'VStack HStack ZStack LazyVStack LazyHStack LazyVGrid LazyHGrid Grid GridRow FlowLayout ' +
  'GeometryReader ScrollViewReader EnvironmentValuesReader NamespaceReader GlassEffectContainer ' +
  'ArrangementView AccessoryWidgetBackground ExternalDisplayContent ScrollView List Form Section Card ' +
  'DisclosureGroup LabeledContent TabView Tab TabSection ForEach ReorderableForEach ReorderableList ' +
  'Text TimerText DateLabel DateRangeLabel DateIntervalLabel TimerIntervalLabel Label Markdown ' +
  'Image AsyncImage AnimatedImage AnimatedGif AnimatedFrames SVG SvgView QRImage QrCode ' +
  'Color LinearGradient RadialGradient AngularGradient Button EditButton ControlWidgetButton ' +
  'Link ShareLink Toggle ControlWidgetToggle TextField SecureField TextEditor Editor SearchBar ' +
  'Slider Stepper Picker MultiPicker MultiColumnsPicker SegmentedControl DatePicker ColorPicker ' +
  'ProgressView Gauge Spacer Divider Menu ContentUnavailableView EmptyState EmptyView WebView ' +
  'VideoPlaybackView VideoPlaybackPlayer AVPlayerView VideoPlayer VideoPreviewView CaptureVideoPreviewView ' +
  'VideoRecorderPreviewView SampleBufferView DirectoryBrowserView Map MapReader Marker Annotation ' +
  'MapCircle MapPolyline MapPolygon MapCompass MapScaleView MapPitchToggle MapUserLocationButton LookAroundPreview ' +
  'Chart BarChart BarStackChart Bar1DChart BarGanttChart LineChart LineCategoryChart LinePlot ' +
  'AreaChart AreaStackChart AreaPlot RangeAreaChart PieChart DonutChart PointChart PointCategoryChart ' +
  'Point1DChart RuleChart RuleLineForLabelChart RuleLineForValueChart RectChart RectAreaChart HeatMapChart ' +
  'BarMark LineMark AreaMark SectorMark PointMark RuleMark ChartOverlay Canvas TimelineCanvas ' +
  'PathShape CustomShape Shape Rectangle RoundedRectangle UnevenRoundedRectangle ConcentricRectangle Circle Capsule Ellipse ' +
  'AirPlayRoutePicker AudioUnitView LivePhotoView LiveTextView RealityView Table WidgetPreview RatingStars ' +
  'LiveActivityUI LiveActivityUIExpandedLeading LiveActivityUIExpandedTrailing LiveActivityUIExpandedCenter ' +
  'LiveActivityUIExpandedBottom LiveActivityUICompactLeading LiveActivityUICompactTrailing LiveActivityUIMinimal ' +
  'HeroCard MetricCard MetricGrid Badge AlertBanner Sparkline Timeline Avatar CodeBlock Mermaid TtsBar Chip Chips KvList ' +
  'TimelineView ViewThatFits Popover ' +
  'Fragment ThemeProvider ErrorBoundary Skeleton AnimatedNumber FloatingActionBar AudioPlayerBar MediaCard ToastBanner BottomSheet Toast'
).split(' '));

// Authoritative non-JSX exports from scripting_runtime.dart & mini_app_capabilities.dart
export const SCRIPTING_API_EXPORTS = new Set((
  'useState useEffect useLayoutEffect useMemo useCallback useRef useReducer createContext useContext ' +
  'useObservable Observable useColorScheme useDismiss useWindowDimensions useNavigation useKeyboardVisible ' +
  'useEffectEvent useSelector useCancelToken useAgentResponse useId useTransition useDeferredValue ' +
  'useImperativeHandle useSyncExternalStore useTheme useReducedMotion memo forwardRef React ' +
  'withAnimation Animation Transition ButtonStyle PickerStyle ListStyle DatePickerStyle DatePickerComponents ' +
  'ControlGroupStyle Visibility NavigationSplitViewVisibility NavigationSplitViewColumn ChartMarkStackingMethod ' +
  'PIPStatus Font Point MapCoordinate MapRegion MapCameraPosition CancelToken CancelError AbortEvent ' +
  'AbortController AbortSignal Headers gradient ViewModifiers modifiers RotateGesture DragGesture ' +
  'MagnifyGesture LongPressGesture TapGesture SpatialTapGesture SimultaneousGesture SequenceGesture ExclusiveGesture ' +
  'ChartGesture ChartPlotProxy ChartPlotStyle GestureInfo NavigationPath ' +
  'EventSource DOMParser XMLSerializer FormData URL URLSearchParams TextEncoder TextDecoder Blob File Request Response BroadcastChannel ' +
  'AppEventListenerManager AppIntentProtocol AlarmLiveActivity CanvasGradient CanvasPattern ' +
  'CanvasRenderingContext TextMetrics IntentValue IntentTextValue IntentAttributedTextValue IntentJsonValue ' +
  'IntentURLValue IntentFileValue IntentFileURLValue IntentImageValue IntentViewValue ' +
  'IntentRequestConfirmationValue IntentSnippetIntentValue ReadableStream ReadableStreamDefaultController ' +
  'ReadableStreamDefaultReader WritableStream WritableStreamDefaultController WritableStreamDefaultWriter ' +
  'TransformStream TransformStreamDefaultController Storage localStorage FileManager fetch WebSocket UUID ' +
  'SharedAudioSession VideoPlaybackController Pasteboard Clipboard HapticFeedback Haptics HapticEngine ' +
  'HapticPattern HapticEvent Notification Device Dialog Path Path2D Crypto JWT Data UIImage Safari Browser ' +
  'ShareSheet Speech AudioPlayer Photo Photos Camera DocumentPicker Keychain Script AppEvents ScriptSession ' +
  'Widget ControlWidget LiveActivity Network Zip Archive Database SQLite Calendar Reminder Reminders ' +
  'Contacts Contact Location Health HealthUnit Shortcut Shortcuts QuickLook WebViewController WebScraper ' +
  'EditorController BackgroundKeeper AppIntentManager Intent CustomKeyboard SSHClient Assistant L10n ' +
  'DateFormatter DateComponents QRCode LocalAuth CloudSharedData GrassBag gb Accessibility ImageRenderer ' +
  'ScreenshotMaker RemotePush Translation Weather VideoPlaybackCache VideoPictureInPictureController ' +
  'AudioRecorder VideoRecorder DownloadManager BackgroundURLSession OAuth2 SpeechRecognition NaturalLanguage ' +
  'Vision PDFDocument SystemMusicPlayer MediaLibrary Mail MessageUI AppStore Spotlight AlarmManager Bonjour ' +
  'HomeKit HMHomeManager ScreenCapture HeadphoneMotionManager BluetoothCentralManager BluetoothPeripheralManager ' +
  'BluetoothBackground MapSearch MapDirections MapSnapshotter MapLookAround MapUtils GitHub Keyboard FontPicker ' +
  'DocumentInteraction AirPlay AVPlayer AVAsset AVAudio AVAudioEngine AVCaptureDevice AudioCapture Sound ' +
  'MediaPlayer MediaComposer VideoEditor ImageIO ExternalDisplay IntentMemoryStorage DeviceServices MailUI ' +
  'TranslationUIProvider LanguageModelSession AssistantTool HttpServer HttpRequest HttpResponse WebSocketSession ' +
  'SocketIOClient SocketManager SFTPClient Shell Python Rime Thread CalendarEvent RecurrenceRule RecurrenceEnd ' +
  'EventAlarm ChartAxisLabelFormat EditMode UIImageSymbolConfiguration TabViewCustomization'
).split(' '));

export const SCRIPTING_EXPORTS = new Set([...JSX_COMPONENT_WHITELIST, ...SCRIPTING_API_EXPORTS]);

const COMPONENT_MISTAKES = {
  FlatList: '改用 <List> 搭配 <ForEach>',
  SectionList: '改用 <List> 搭配 <Section> 与 <ForEach>',
  TouchableOpacity: '改用 <Button title="..." action={...} />',
  TouchableHighlight: '改用 <Button title="..." action={...} />',
  Pressable: '改用 <Button> 或 onTapGesture',
  View: '改用 <VStack>、<HStack> 或 <ZStack>',
  TextInput: '改用 <TextField value={...} onChanged={...} />',
  Switch: '改用 <Toggle value={...} onChanged={...} />',
  ActivityIndicator: '改用 <ProgressView />',
  SafeAreaView: '改用 <NavigationStack>',
  Modal: '改用 sheet 修饰器或 <BottomSheet>',
  StyleSheet: 'Scripting 不支持 React Native StyleSheet，请用语义组件 props 或 style={{ ... }}',
};

const BANNED_HTML_TAGS = new Set(
  'div span table thead tbody tr td th p h1 h2 h3 h4 h5 h6 ul ol li a img input button form select option textarea header footer nav main article aside br hr'.split(' '),
);
const BANNED_PACKAGES = new Set(['react', 'react-dom', 'react-native', 'vue', 'svelte', 'preact', 'angular']);
const NODE_BUILTIN_SHIMS = new Set(
  'process path url crypto events buffer util fs fs/promises os querystring assert stream string_decoder http https zlib timers timers/promises'.split(' '),
);
const CARD_TAGS = new Set(['Card', 'Section', 'GroupBox']);
const ONCHANGE_TAGS = new Set(['TextField', 'SecureField', 'TextEditor', 'SearchBar', 'Toggle', 'Slider', 'Picker', 'SegmentedControl', 'DatePicker', 'Stepper']);
const STYLE_KEYS = new Set(
  'padding margin width height minWidth maxWidth minHeight maxHeight flex alignSelf surfaceStyle glassBlur glassOpacity backgroundColor backgroundGradient borderRadius borderWidth borderColor borderLeftWidth opacity shadow color fontSize fontWeight lineHeight letterSpacing textAlign fontFamily'.split(' '),
);
const PERM_ALIASES = Object.fromEntries(
  'http:network internet:network fetch:network websocket:network eventsource:network pasteboard:clipboard notification:notifications notify:notifications file:files filemanager:files fs:files document:files photo:media photos:media gallery:media vision:media ocr:media mic:speech microphone:speech tts:speech localauth:biometrics local_auth:biometrics biometric:biometrics faceid:biometrics touchid:biometrics calendars:calendar reminder:calendar reminders:calendar eventkit:calendar contact:contacts addressbook:contacts phone:phone_control phonecontrol:phone_control hostrpc:host_rpc'
    .split(' ').map((p) => p.split(':')),
);
const PERM_RULES = [
  [/\bfetch\s*\(/g, 'network', 'fetch'],
  [/\bnew\s+WebSocket\s*\(/g, 'network', 'WebSocket'],
  [/\b(?:new\s+)?EventSource\s*\(/g, 'network', 'EventSource'],
  [/\bFileManager\s*\./g, 'files', 'FileManager'],
  [/\bDocumentPicker\s*\./g, 'files', 'DocumentPicker'],
  [/\bKeychain\s*\./g, 'keychain', 'Keychain'],
  [/\bLocalAuth\s*\./g, 'biometrics', 'LocalAuth'],
  [/\b(?:Contacts|Contact)\s*\./g, 'contacts', 'Contacts'],
  [/\bCalendar\s*\./g, 'calendar', 'Calendar'],
  [/\b(?:Reminder|Reminders)\s*\./g, 'calendar', 'Reminder'],
  [/\bVision\s*\./g, 'media', 'Vision'],
  [/\b(?:GrassBag|gb)\s*\.\s*ai\b/g, 'ai', 'GrassBag.ai'],
  [/\b(?:GrassBag|gb)\s*\.\s*phone\b/g, 'phone_control', 'GrassBag.phone'],
  [/\b(?:GrassBag|gb)\s*\.\s*workspace\b/g, 'workspace', 'GrassBag.workspace'],
  [/\b(?:GrassBag|gb)\s*\.\s*host\b/g, 'host_rpc', 'GrassBag.host'],
  [/\b(?:GrassBag|gb)\s*\.\s*automation\b/g, 'automation', 'GrassBag.automation'],
  [/\bLocation\s*\./g, 'location', 'Location'],
  [/\bCamera\s*\./g, 'camera', 'Camera'],
  [/\bNotification\s*\./g, 'notifications', 'Notification'],
  [/\b(?:Pasteboard|Clipboard)\s*\./g, 'clipboard', 'Clipboard'],
];
const EXPR_KEYWORDS = new Set('return case yield await typeof default else in of throw void delete new'.split(' '));
const HARDCODED_BW_RE = /^(?:#000(?:000)?|#fff(?:fff)?|black|white|rgb\(\s*0\s*,\s*0\s*,\s*0\s*\)|rgb\(\s*255\s*,\s*255\s*,\s*255\s*\))$/i;

export function isSafeMiniAppPath(p) {
  if (typeof p !== 'string' || !p || p.length > 1024 || p.startsWith('/') || UNSAFE_PATH_RE.test(p)) return false;
  return p.split('/').every((s) => s.length > 0 && s !== '.' && s !== '..');
}

function posAt(src, idx) {
  let line = 1, col = 1;
  for (let i = 0; i < idx && i < src.length; i++) {
    if (src.charCodeAt(i) === 10) { line++; col = 1; } else col++;
  }
  return { line, column: col };
}

const isObj = (v) => Boolean(v) && typeof v === 'object' && !Array.isArray(v);
const hasOwn = (o, k) => Object.prototype.hasOwnProperty.call(o, k);

function normPath(raw, base = []) {
  if (typeof raw !== 'string' || raw.startsWith('/') || UNSAFE_PATH_RE.test(raw)) return null;
  const p = [...base];
  for (const s of raw.split('/')) {
    if (!s || s === '.') continue;
    if (s === '..') { if (!p.length) return null; p.pop(); } else p.push(s);
  }
  const j = p.join('/');
  return j && !isSafeMiniAppPath(j) ? null : j;
}

function probeFile(base, files) {
  if (base && !isSafeMiniAppPath(base)) return null;
  if (base && hasOwn(files, base)) return base;
  if (/\.(?:[mc]?jsx?)$/i.test(base)) {
    const st = base.slice(0, base.lastIndexOf('.'));
    for (const e of ['ts', 'tsx']) if (hasOwn(files, `${st}.${e}`)) return `${st}.${e}`;
  }
  for (const c of [base, base ? `${base}/index` : 'index']) {
    if (!c) continue;
    for (const e of ['tsx', 'ts', 'jsx', 'js', 'mjs', 'cjs', 'json']) if (hasOwn(files, `${c}.${e}`)) return `${c}.${e}`;
  }
  return null;
}

function resolveRelative(spec, from, files) {
  const n = normPath(spec, from.split('/').slice(0, -1));
  return n === null ? { traversal: true, resolved: null } : { traversal: false, resolved: probeFile(n, files) };
}

function parseTsconfigPaths(files) {
  const k = Object.keys(files).find((x) => /^(?:ts|js)config\.json$/i.test(x) && typeof files[x] === 'string');
  if (!k || !files[k].trim()) return null;
  let o;
  try {
    const p = JSON.parse(files[k].replace(/"(?:\\.|[^"\\])*"|\/\/[^\n]*|\/\*[\s\S]*?\*\//g, (m) => (m[0] === '"' ? m : '')).replace(/"(?:\\.|[^"\\])*"|,\s*(?=[}\]])/g, (m) => (m[0] === '"' ? m : '')));
    o = isObj(p) && isObj(p.compilerOptions) ? p.compilerOptions : null;
  } catch { return null; }
  if (!o) return null;
  let base = [], hasBase = false, badBase = false;
  if (typeof o.baseUrl === 'string' && o.baseUrl.trim()) {
    hasBase = true;
    const nb = normPath(o.baseUrl.trim());
    if (nb === null) badBase = true;
    else if (nb) base = nb.split('/');
  }
  const exact = new Map(), wild = [];
  if (isObj(o.paths)) {
    for (const [pk, pv] of Object.entries(o.paths)) {
      const pat = pk.trim();
      const tgts = (Array.isArray(pv) ? pv : [pv]).filter((x) => typeof x === 'string' && x.trim()).map((x) => x.trim());
      if (!pat || !tgts.length) continue;
      const st = pat.indexOf('*');
      if (st < 0) exact.set(pat, tgts);
      else if (pat.indexOf('*', st + 1) < 0) wild.push([pat.slice(0, st), pat.slice(st + 1), tgts]);
    }
    wild.sort((a, b) => b[0].length - a[0].length);
  }
  return { base, hasBase, badBase, exact, wild };
}

function resolveAlias(spec, files, ts) {
  if (ts) {
    const cands = [...(ts.exact.get(spec) || [])];
    for (const [pre, suf, tgts] of ts.wild) {
      if (spec.startsWith(pre) && spec.endsWith(suf) && spec.length >= pre.length + suf.length) {
        const cap = spec.slice(pre.length, spec.length - suf.length);
        for (const t of tgts) cands.push(t.replaceAll('*', cap));
      }
    }
    if (cands.length) {
      if (ts.badBase) return { matched: true, traversal: true, resolved: null };
      let bad = false;
      for (const t of cands) {
        const n = normPath(t, ts.base);
        if (n === null) { bad = true; continue; }
        const h = probeFile(n, files);
        if (h) return { matched: true, traversal: false, resolved: h };
      }
      return { matched: true, traversal: bad, resolved: null };
    }
  }
  if (spec.startsWith('@/') || spec.startsWith('~/')) {
    const r = spec.slice(2);
    if (!r) return { matched: true, traversal: false, resolved: null };
    const rn = normPath(r);
    if (rn === null) return { matched: true, traversal: true, resolved: null };
    for (const pre of ['src/', '']) {
      const h = probeFile(`${pre}${rn}`, files);
      if (h) return { matched: true, traversal: false, resolved: h };
    }
    return { matched: true, traversal: false, resolved: null };
  }
  if (ts?.hasBase && !ts.badBase) {
    const n = normPath(spec, ts.base);
    if (n !== null) {
      const h = probeFile(n, files);
      if (h) return { matched: true, traversal: false, resolved: h };
    }
  }
  return { matched: false, traversal: false, resolved: null };
}

function normalizePerm(raw) {
  const norm = String(raw ?? '').trim().toLowerCase().replace(/-/g, '_');
  return PERM_ALIASES[norm] || norm;
}

function stripCommentsAndStrings(src) {
  // Replace comment & string interiors with spaces (preserving newlines) so regexes & offsets stay exact.
  const out = src.split('');
  const len = src.length;
  const unterminated = [];
  let i = 0;
  while (i < len) {
    const ch = src[i], next = src[i + 1];
    if (ch === '/' && next === '/') {
      out[i] = ' '; out[i + 1] = ' '; i += 2;
      while (i < len && src[i] !== '\n') { out[i++] = ' '; }
    } else if (ch === '/' && next === '*') {
      const start = i; out[i] = ' '; out[i + 1] = ' '; i += 2;
      let closed = false;
      while (i < len) {
        if (src[i] === '*' && src[i + 1] === '/') { out[i] = ' '; out[i + 1] = ' '; i += 2; closed = true; break; }
        if (src[i] !== '\n') out[i] = ' ';
        i++;
      }
      if (!closed) unterminated.push({ offset: start, kind: '块注释 /* ... */' });
    } else if (ch === '/' && next !== '/' && next !== '*') {
      let prev = i - 1;
      while (prev >= 0 && /\s/.test(out[prev])) prev--;
      const pc = prev >= 0 ? out[prev] : '';
      if ((!pc || '(=,[!&|?:;{}\n'.includes(pc)) && !(pc === '}' && next === '>')) {
        let k = i + 1, inClass = false, closed = false;
        while (k < len && src[k] !== '\n') {
          if (src[k] === '\\') { k += 2; continue; }
          if (src[k] === '[') inClass = true;
          else if (src[k] === ']') inClass = false;
          else if (src[k] === '/' && !inClass) { closed = true; break; }
          k++;
        }
        if (closed) {
          for (let z = i; z <= k; z++) out[z] = ' ';
          i = k + 1;
          continue;
        }
      }
      i++;
    } else if (ch === '"' || ch === "'" || ch === '`') {
      if (ch === "'" && i > 0 && /[A-Za-z]/.test(src[i - 1]) && /[A-Za-z]/.test(src[i + 1] || '')) {
        i++; continue;
      }
      const quote = ch, start = i++;
      let closed = false;
      while (i < len) {
        const c = src[i];
        if (c === '\\') { if (i + 1 < len && src[i + 1] !== '\n') out[i + 1] = ' '; out[i] = ' '; i += 2; continue; }
        if (quote === '`' && c === '$' && src[i + 1] === '{') {
          let depth = 1; i += 2;
          while (i < len && depth > 0) {
            if (src[i] === '{') depth++;
            else if (src[i] === '}') depth--;
            i++;
          }
          continue;
        }
        if (c === quote) { closed = true; i++; break; }
        if (quote !== '`' && c === '\n') break;
        if (c !== '\n') out[i] = ' ';
        i++;
      }
      if (!closed) unterminated.push({ offset: start, kind: `字符串 ${quote}...${quote}` });
    } else i++;
  }
  return { masked: out.join(''), unterminated };
}

function collectLocalSymbols(masked) {
  const local = new Set();
  for (const m of masked.matchAll(/\b(?:function|class|const|let|var)\s+([A-Z][A-Za-z0-9_]*)\b/g)) local.add(m[1]);
  return local;
}

function parseProps(raw, baseOffset) {
  const props = [];
  let i = 0;
  const len = raw.length;
  while (i < len) {
    while (i < len && /\s/.test(raw[i])) i++;
    if (i >= len) break;
    if (raw[i] === '{' && raw.slice(i, i + 4).startsWith('{...')) {
      let d = 1; i++;
      while (i < len && d > 0) { if (raw[i] === '{') d++; else if (raw[i] === '}') d--; i++; }
      continue;
    }
    const nameStart = i;
    while (i < len && /[A-Za-z0-9_$-]/.test(raw[i])) i++;
    const name = raw.slice(nameStart, i);
    if (!name) { i++; continue; }
    while (i < len && /\s/.test(raw[i])) i++;
    let value = true, isExpr = false;
    if (raw[i] === '=') {
      i++;
      while (i < len && /\s/.test(raw[i])) i++;
      if (raw[i] === '"' || raw[i] === "'") {
        const q = raw[i++], s = i;
        while (i < len && raw[i] !== q) { if (raw[i] === '\\') i++; i++; }
        value = raw.slice(s, i);
        if (raw[i] === q) i++;
      } else if (raw[i] === '{') {
        isExpr = true;
        const s = ++i;
        let d = 1;
        while (i < len && d > 0) {
          const c = raw[i];
          if (c === '"' || c === "'" || c === '`') {
            i++; while (i < len && raw[i] !== c) { if (raw[i] === '\\') i++; i++; }
          } else if (c === '{') d++;
          else if (c === '}') d--;
          i++;
        }
        value = raw.slice(s, Math.max(s, i - 1)).trim();
      }
    }
    props.push({ name, value, isExpr, offset: baseOffset + nameStart });
  }
  return props;
}

function validateManifest(raw, file, push) {
  let manifest;
  try { manifest = JSON.parse(raw); } catch (err) {
    push('error', file, 1, 1, 'MANIFEST_INVALID_JSON', `script.json JSON 语法错误：${err.message}`, '修复 JSON 格式');
    return null;
  }
  if (!isObj(manifest)) {
    push('error', file, 1, 1, 'MANIFEST_INVALID', 'script.json 根节点必须是对象', '改为合法 JSON 对象');
    return null;
  }
  if (typeof manifest.id !== 'string' || !manifest.id.trim()) {
    push('error', file, 1, 1, 'MANIFEST_MISSING_FIELD', 'script.json 缺少必填字段 "id"', '补充非空 "id"');
  }
  const n = manifest.name;
  const okName = (typeof n === 'string' && n.trim()) || (isObj(n) && Object.values(n).some((v) => typeof v === 'string' && v.trim()));
  if (!okName) {
    push('error', file, 1, 1, 'MANIFEST_MISSING_FIELD', 'script.json 缺少必填字段 "name"', '补充非空字符串或多语言对象');
  }
  if (manifest.entryFile !== undefined && (typeof manifest.entryFile !== 'string' || !manifest.entryFile.trim())) {
    push('error', file, 1, 1, 'MANIFEST_MISSING_FIELD', 'script.json 的 "entryFile" 必须为非空字符串', '省略以默认 index.tsx 或填有效路径');
  }
  if (manifest.theme !== undefined) {
    const t = manifest.theme;
    if (!isObj(t)) {
      push('error', file, 1, 1, 'THEME_INVALID', 'theme 必须是对象', '使用 theme: { preset: "liquidGlass" }');
    } else {
      for (const [k, s, code] of [
        ['preset', THEME_PRESETS, 'THEME_INVALID_PRESET'],
        ['surfaceStyle', SURFACE_STYLES, 'THEME_INVALID_SURFACE'],
        ['colorScheme', COLOR_SCHEMES, 'THEME_INVALID_COLOR_SCHEME'],
        ['density', DENSITIES, 'THEME_INVALID_DENSITY'],
      ]) {
        if (t[k] !== undefined && !s.has(t[k])) push('error', file, 1, 1, code, `非法的 theme.${k}: "${t[k]}"`, `可选值：${[...s].join(', ')}`);
      }
      for (const [k, min, max] of [['glassBlur', 0, 32], ['glassOpacity', 0.35, 1], ['radiusScale', 0.4, 1.8], ['typographyScale', 0.85, 1.35]]) {
        if (t[k] !== undefined && (typeof t[k] !== 'number' || !Number.isFinite(t[k]) || t[k] < min || t[k] > max)) {
          push('error', file, 1, 1, 'THEME_OUT_OF_RANGE', `theme.${k} 越界（${t[k]}），范围 [${min}, ${max}]`, `调整至 ${min}..${max}`);
        }
      }
      if (t.accentColor !== undefined) {
        const ac = t.accentColor;
        if (typeof ac !== 'string' || !ac.trim() || (ac.trim().startsWith('#') && !/^#(?:[0-9a-fA-F]{3}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8})$/.test(ac.trim()))) {
          push('error', file, 1, 1, 'THEME_INVALID_COLOR', `非法的 theme.accentColor: "${ac}"`, '使用语义色名或 #RRGGBB');
        }
      }
      if (t.background?.type !== undefined && !BG_TYPES.has(t.background.type)) {
        push('error', file, 1, 1, 'THEME_INVALID_BACKGROUND', `非法的 theme.background.type: "${t.background.type}"`, `可选值：${[...BG_TYPES].join(', ')}`);
      }
    }
  }
  return manifest;
}

export function validateMiniAppProject({ files, entryFile, strictDesignAudit = false } = {}) {
  const started = Date.now();
  const errors = [];
  const warnings = [];
  const designWarnings = [];
  const push = (bucket, file, line, column, code, message, fixHint) => {
    const sev = bucket === 'design' ? (strictDesignAudit ? 'error' : 'warning') : bucket;
    const item = { file, line, column, code, severity: sev, message, fixHint };
    if (bucket === 'error') errors.push(item);
    else if (bucket === 'warning') warnings.push(item);
    else designWarnings.push(item);
  };

  if (!isObj(files) || !Object.keys(files).length) {
    push('error', '', 1, 1, 'EMPTY_PROJECT', 'files 必须为非空对象', '提供 script.json 与 index.tsx');
    return { ok: false, errors, warnings, designWarnings, stats: { fileCount: 0, scriptFileCount: 0, errorCount: 1, warningCount: 0, designWarningCount: 0, durationMs: Date.now() - started, entryFile: entryFile || 'index.tsx' } };
  }

  for (const [p, content] of Object.entries(files)) {
    if (!isSafeMiniAppPath(p)) push('error', p, 1, 1, 'UNSAFE_PATH', `文件路径不安全：${p}`, '改用包内相对路径');
    if (typeof content !== 'string') push('error', p, 1, 1, 'INVALID_FILE_CONTENT', `文件内容必须为字符串：${p}`, '转为字符串');
  }

  let manifest = null;
  if (typeof files['script.json'] === 'string') manifest = validateManifest(files['script.json'], 'script.json', push);
  else push('warning', 'script.json', 1, 1, 'MANIFEST_MISSING', '缺少 script.json', '补充 script.json');

  const declaredPerms = new Set(Array.isArray(manifest?.permissions) ? manifest.permissions.map(normalizePerm) : []);
  if (Array.isArray(manifest?.skills)) {
    for (const sk of manifest.skills) {
      if (sk?.entry && !hasOwn(files, sk.entry)) push('error', 'script.json', 1, 1, 'SKILL_ENTRY_MISSING', `技能 "${sk.id || ''}" 入口不存在：${sk.entry}`, `创建 ${sk.entry}`);
    }
  }

  const resolvedEntry = entryFile || (typeof manifest?.entryFile === 'string' && manifest.entryFile.trim()) || 'index.tsx';
  if (!isSafeMiniAppPath(resolvedEntry)) push('error', resolvedEntry, 1, 1, 'UNSAFE_PATH', `入口路径不安全：${resolvedEntry}`, '改为相对路径');
  else if (!hasOwn(files, resolvedEntry)) push('error', resolvedEntry, 1, 1, 'MISSING_ENTRY_FILE', `找不到入口文件：${resolvedEntry}`, `创建 ${resolvedEntry}`);

  const tsConfig = parseTsconfigPaths(files);

  let scriptFileCount = 0;
  for (const [file, src] of Object.entries(files)) {
    if (typeof src !== 'string' || !SCRIPT_EXT_RE.test(file) || file.toLowerCase().endsWith('.d.ts')) continue;
    scriptFileCount++;
    const emit = (b, off, code, msg, hint) => {
      const p = posAt(src, off);
      push(b, file, p.line, p.column, code, msg, hint);
    };
    const { masked, unterminated } = stripCommentsAndStrings(src);
    for (const u of unterminated) emit('error', u.offset, 'SYNTAX_UNTERMINATED', `未闭合的${u.kind}`, '补全闭合符号');

    const bStack = [], pairs = { '(': ')', '{': '}', '[': ']' }, closers = { ')': '(', '}': '{', ']': '[' };
    for (let i = 0; i < masked.length; i++) {
      const c = masked[i];
      if (pairs[c]) bStack.push({ c, i });
      else if (closers[c]) {
        const top = bStack[bStack.length - 1];
        if (!top || top.c !== closers[c]) emit('error', i, 'SYNTAX_UNMATCHED_BRACKET', `不匹配的括号 "${c}"`, '检查括号配对');
        else bStack.pop();
      }
    }
    for (const u of bStack) emit('error', u.i, 'SYNTAX_UNCLOSED_BRACKET', `未闭合的括号 "${u.c}"`, `补充 "${pairs[u.c]}"`);

    const localSymbols = collectLocalSymbols(masked);
    const trackLocal = (clause) => { for (const im of clause.matchAll(/\b([A-Z][A-Za-z0-9_]*)\b/g)) localSymbols.add(im[1]); };
    for (const m of src.matchAll(/\b(import|export)\s+(type\s+)?([\s\S]*?)\bfrom\s*(['"])([^'"]+)\4/g)) {
      if (masked[m.index] === ' ') continue;
      const isTypeOnly = Boolean(m[2]), clause = m[3].trim(), spec = m[5].trim();
      if (spec.startsWith('./') || spec.startsWith('../') || spec.startsWith('/')) {
        if (spec.startsWith('/')) emit('error', m.index, 'IMPORT_PATH_TRAVERSAL', `禁止绝对路径导入 "${spec}"`, '改用相对路径');
        else {
          const res = resolveRelative(spec, file, files);
          if (res.traversal) emit('error', m.index, 'IMPORT_PATH_TRAVERSAL', `相对导入越界："${spec}"`, '移除越界 ..');
          else if (!res.resolved) emit('error', m.index, 'IMPORT_NOT_FOUND', `找不到模块："${spec}"`, '确认文件存在');
          else trackLocal(clause);
        }
        continue;
      }
      if (spec === 'scripting' || spec === 'grassbag' || spec === '@grassbag/scripting' || spec.startsWith('scripting/')) {
        const nb = clause.match(/\{([\s\S]*?)\}/);
        if (nb && !isTypeOnly) {
          for (const rawItem of nb[1].split(',')) {
            const item = rawItem.trim();
            if (!item || item.startsWith('type ')) continue;
            const orig = item.split(/\s+as\s+/)[0].trim();
            if (orig && !SCRIPTING_EXPORTS.has(orig)) {
              emit('error', m.index, 'SCRIPTING_UNKNOWN_IMPORT', `"scripting" 不存在 "${orig}"`, COMPONENT_MISTAKES[orig] || '核对 "scripting" 白名单');
            }
          }
        }
        continue;
      }
      const ar = resolveAlias(spec, files, tsConfig);
      if (ar.matched) {
        if (ar.traversal) emit('error', m.index, 'IMPORT_PATH_TRAVERSAL', `别名导入越界："${spec}"`, '移除越界路径映射');
        else if (!ar.resolved) emit('error', m.index, 'IMPORT_NOT_FOUND', `找不到别名模块："${spec}"`, '检查文件或 tsconfig.json paths');
        else trackLocal(clause);
        continue;
      }
      const bare = spec.startsWith('node:') ? spec.slice(5) : spec;
      if (BANNED_PACKAGES.has(spec.split('/')[0])) emit('error', m.index, 'IMPORT_BANNED_PACKAGE', `禁止导入 "${spec}"`, '改用 from "scripting"');
      else if (!NODE_BUILTIN_SHIMS.has(bare)) emit('error', m.index, 'IMPORT_UNSUPPORTED_PACKAGE', `不支持第三方包："${spec}"`, '改用 "scripting" 或包内模块');
    }

    for (const [re, code, msg, hint] of [
      [/\bdocument\s*\./g, 'SECURITY_FORBIDDEN_DOM', '禁止访问 document.*', '改用 Scripting 组件'],
      [/\bwindow\s*\.\s*(?:alert|confirm|prompt|open|location|document)\b/g, 'SECURITY_FORBIDDEN_DOM', '禁止使用 window.* API', '改用 Dialog/Safari'],
      [/\beval\s*\(/g, 'SECURITY_FORBIDDEN_EVAL', '禁止调用 eval()', '移除 eval'],
      [/\bnew\s+Function\s*\(/g, 'SECURITY_FORBIDDEN_EVAL', '禁止 new Function()', '改用静态函数'],
      [/\b(?:e|ev|evt|event)\s*\.\s*target\s*\.\s*value\b/g, 'DOM_EVENT_TARGET', '禁止读取 event.target.value', 'onChanged 直接传新值'],
    ]) {
      for (const m of masked.matchAll(re)) emit('error', m.index, code, msg, hint);
    }
    for (const m of src.matchAll(/\b(?:sk-[A-Za-z0-9]{20,}|ghp_[A-Za-z0-9]{20,}|AKIA[0-9A-Z]{16})\b/g)) {
      emit('warning', m.index, 'SECURITY_HARDCODED_SECRET', '疑似硬编码密钥', '改用 Keychain');
    }
    for (const [re, perm, api] of PERM_RULES) {
      if (declaredPerms.has(perm)) continue;
      const m = re.exec(masked);
      re.lastIndex = 0;
      if (m) emit('warning', m.index, 'PERMISSION_UNDECLARED', `调用 ${api} 未声明权限 "${perm}"`, `在 permissions 加入 "${perm}"`);
    }

    // 4) JSX tag matching, whitelist, props contract & iOS 27 design audit
    if (/\.(?:[jt]sx)$/i.test(file)) {
      const jsxStack = [];
      const inMapCall = (idx) => {
        const before = masked.slice(Math.max(0, idx - 180), idx);
        return /\.map\s*\([^)]*=>\s*\(?[^;]*$/.test(before);
      };
      let i = 0;
      while (i < src.length) {
        if (masked[i] !== '<') { i++; continue; }
        if (src.slice(i, i + 2) === '<>') { jsxStack.push({ tag: '', offset: i }); i += 2; continue; }
        if (src.slice(i, i + 3) === '</>') {
          const top = jsxStack.pop();
          if (!top || top.tag !== '') {
            const p = posAt(src, i);
            push('error', file, p.line, p.column, 'JSX_TAG_MISMATCH', '多余或不匹配的 Fragment 闭合标签 </>', '检查 JSX Fragment 配对');
          }
          i += 3; continue;
        }
        if (src[i + 1] === '/') {
          const cm = src.slice(i).match(/^<\/\s*([A-Za-z][A-Za-z0-9_.]*)\s*>/);
          if (cm) {
            const closeTag = cm[1];
            const top = jsxStack.pop();
            if (!top || top.tag !== closeTag) {
              const p = posAt(src, i);
              push('error', file, p.line, p.column, 'JSX_TAG_MISMATCH', `JSX 闭合标签 </${closeTag}> 与 <${top?.tag || 'none'}> 不匹配`, '检查 JSX 标签嵌套与闭合');
            }
            i += cm[0].length; continue;
          }
        }
        // Heuristic: distinguish JSX opening tag from TS generic or `<` operator
        let prevIdx = i - 1;
        while (prevIdx >= 0 && /\s/.test(masked[prevIdx])) prevIdx--;
        const prevCh = prevIdx >= 0 ? masked[prevIdx] : '';
        let prevWord = '';
        if (/[A-Za-z0-9_$]/.test(prevCh)) {
          let w = prevIdx;
          while (w >= 0 && /[A-Za-z0-9_$]/.test(masked[w])) w--;
          prevWord = masked.slice(w + 1, prevIdx + 1);
        }
        const canStartJsx = !prevCh || !(/[0-9)\]]/.test(prevCh) || (prevWord && !EXPR_KEYWORDS.has(prevWord)));
        const om = canStartJsx ? src.slice(i).match(/^<([A-Za-z][A-Za-z0-9_.]*)(?=[\s/>])/) : null;
        if (!om) { i++; continue; }

        const tag = om[1];
        const tagStart = i;
        let j = i + om[0].length;
        let braceDepth = 0;
        while (j < src.length) {
          const c = src[j];
          if (c === '"' || c === "'" || c === '`') {
            j++; while (j < src.length && src[j] !== c) { if (src[j] === '\\') j++; j++; }
            j++; continue;
          }
          if (c === '{') braceDepth++;
          else if (c === '}') braceDepth = Math.max(0, braceDepth - 1);
          else if (c === '>' && braceDepth === 0) break;
          j++;
        }
        if (j >= src.length) { i++; continue; }
        const selfClosing = src[j - 1] === '/';
        const attrRaw = src.slice(i + om[0].length, selfClosing ? j - 1 : j);
        const props = parseProps(attrRaw, i + om[0].length);
        const p = posAt(src, tagStart);
        const propMap = new Map(props.map((pr) => [pr.name, pr]));

        // Tag whitelist & banned HTML
        if (BANNED_HTML_TAGS.has(tag)) {
          push('error', file, p.line, p.column, 'JSX_BANNED_HTML', `禁止使用 HTML 标签 <${tag}>`, '改用 Scripting 原生语义组件（VStack/HStack/Text/Button/List/Section）');
          push('design', file, p.line, p.column, 'DESIGN_BANNED_HTML', `设计反模式：禁止 HTML 标签 <${tag}>`, '改用 Scripting 原生语义组件以获得 iOS 27 液态玻璃质感');
        } else if (/^[A-Z]/.test(tag)) {
          const baseTag = tag.split('.')[0];
          if (!JSX_COMPONENT_WHITELIST.has(tag) && !localSymbols.has(baseTag)) {
            const hint = COMPONENT_MISTAKES[tag] || '请确认组件已在本地定义或属于 "scripting" 组件白名单';
            push('error', file, p.line, p.column, 'JSX_UNKNOWN_COMPONENT', `未知 JSX 组件 <${tag}>`, hint);
          }
        } else {
          push('error', file, p.line, p.column, 'JSX_UNKNOWN_TAG', `不支持的小写 JSX 标签 <${tag}>`, '改用 Scripting 原生组件');
        }

        // Common prop mistakes & contracts
        if (propMap.has('onClick')) {
          const pp = posAt(src, propMap.get('onClick').offset);
          push('error', file, pp.line, pp.column, 'PROP_WRONG_EVENT_NAME', `<${tag}> 不应使用 onClick`, '改用 action={() => ...}（或 onTapGesture）');
        }
        if (ONCHANGE_TAGS.has(tag) && propMap.has('onChange')) {
          const pp = posAt(src, propMap.get('onChange').offset);
          push('error', file, pp.line, pp.column, 'PROP_WRONG_EVENT_NAME', `<${tag}> 应使用 onChanged 而非 onChange`, '改为 onChanged={(value) => ...}');
        }
        if (propMap.has('className')) {
          const pp = posAt(src, propMap.get('className').offset);
          push('warning', file, pp.line, pp.column, 'PROP_UNSUPPORTED_CLASSNAME', `<${tag}> 不支持 CSS className`, '使用内置语义组件 props 或 style={{ ... }}');
        }
        if (tag === 'Button') {
          if (selfClosing && !propMap.has('title') && !propMap.has('label') && !propMap.has('systemImage') && !propMap.has('icon')) {
            push('warning', file, p.line, p.column, 'PROP_MISSING_REQUIRED', '<Button /> 缺少 title 或子内容', '添加 title="操作" 或包裹子视图');
          }
          if (!propMap.has('action') && !propMap.has('onPress') && !propMap.has('onTap') && !propMap.has('onClick')) {
            push('warning', file, p.line, p.column, 'PROP_MISSING_ACTION', '<Button> 缺少 action 回调', '添加 action={() => ...}');
          }
        }
        if (tag === 'TextField' || tag === 'SecureField' || tag === 'TextEditor') {
          if (!propMap.has('value') && !propMap.has('text')) {
            push('warning', file, p.line, p.column, 'PROP_MISSING_REQUIRED', `<${tag}> 缺少 value 属性`, '传入受控状态 value={...}');
          }
          if (!propMap.has('onChanged') && !propMap.has('onChange') && !propMap.has('onChangeText')) {
            push('warning', file, p.line, p.column, 'PROP_MISSING_REQUIRED', `<${tag}> 缺少 onChanged 回调`, '传入 onChanged={(text) => ...}');
          }
        }
        if (tag === 'Picker' && propMap.has('options') && /^\[\s*\]$/.test(String(propMap.get('options').value))) {
          const pp = posAt(src, propMap.get('options').offset);
          push('error', file, pp.line, pp.column, 'PROP_EMPTY_OPTIONS', '<Picker> 的 options 不能为空数组', '提供至少 1 个 { label, value } 选项');
        }

        const inForEach = jsxStack.some((el) => el.tag === 'ForEach' || el.tag === 'ReorderableForEach') || inMapCall(tagStart);
        if (inForEach && !propMap.has('key') && jsxStack[jsxStack.length - 1]?.tag === 'ForEach') {
          push('warning', file, p.line, p.column, 'JSX_MISSING_KEY', `ForEach 内的 <${tag}> 建议显式提供稳定 key`, '添加 key={item.id}');
        }

        // Design anti-patterns
        if (CARD_TAGS.has(tag) && jsxStack.some((el) => CARD_TAGS.has(el.tag))) {
          push('design', file, p.line, p.column, 'DESIGN_NESTED_CARD', `禁止盒子套盒子：<${tag}> 不应嵌套在 Card/Section 内`, '在 Section 内直接放置行内容、LabeledContent 或 Divider');
        }
        const styleProp = propMap.get('style');
        const styleStr = styleProp?.isExpr ? String(styleProp.value) : '';
        if (styleStr) {
          for (const km of styleStr.matchAll(/(?:^|[{,\s])([a-zA-Z_$][a-zA-Z0-9_$]*)\s*:/g)) {
            if (!STYLE_KEYS.has(km[1])) {
              const pp = posAt(src, styleProp.offset);
              push('warning', file, pp.line, pp.column, 'STYLE_UNKNOWN_KEY', `style 中包含未在白名单的键 "${km[1]}"`, '仅使用 Scripting style 白名单属性');
            }
          }
        }
        if (inForEach && (propMap.has('glassEffect') || propMap.has('glassBlur') || /\bglassBlur\s*:/.test(styleStr))) {
          push('design', file, p.line, p.column, 'DESIGN_HEAVY_GLASS_LIST', `禁止在列表循环内对 <${tag}> 使用 glassEffect/glassBlur`, '将列表行保持轻量平透，避免破坏 120Hz 滚动帧率');
        }
        if (tag === 'Button') {
          const hVal = propMap.has('height') ? Number(propMap.get('height').value) : Number(styleStr.match(/\bheight\s*:\s*(\d+(?:\.\d+)?)/)?.[1]);
          if (Number.isFinite(hVal) && hVal > 54) {
            push('design', file, p.line, p.column, 'DESIGN_OVERSIZED_BUTTON', `按钮高度 ${hVal}pt 过大（上限 54pt）`, '遵循 iOS 27 按钮高度规范（主 CTA 44pt，次操作 38pt）');
          }
        }
        const bgCandidates = [
          propMap.get('background')?.value,
          propMap.get('backgroundColor')?.value,
          ...Array.from(styleStr.matchAll(/\bbackgroundColor\s*:\s*['"]([^'"]+)['"]/g), (m) => m[1]),
        ].filter((v) => typeof v === 'string');
        for (const bg of bgCandidates) {
          const clean = bg.replace(/^['"]|['"]$/g, '').trim();
          const adaptedCtx = styleStr + String(propMap.get('background')?.value || '') + String(propMap.get('backgroundColor')?.value || '');
          if (HARDCODED_BW_RE.test(clean) && !/colorScheme|theme/i.test(adaptedCtx)) {
            push('design', file, p.line, p.column, 'DESIGN_HARDCODED_COLOR', `<${tag}> 硬编码了纯黑/纯白背景 "${clean}" 且缺少深浅色适配`, '省略硬编码背景以继承默认主题，或使用 useTheme()/useColorScheme() 语义色');
          }
        }

        if (!selfClosing) jsxStack.push({ tag, offset: tagStart });
        i = j + 1;
      }
      for (const unclosed of jsxStack) {
        const p = posAt(src, unclosed.offset);
        push('error', file, p.line, p.column, 'JSX_UNCLOSED_TAG', `未闭合的 JSX 标签 <${unclosed.tag || ''}>`, `补充对应的 </${unclosed.tag || ''}>`);
      }
    }
  }

  return {
    ok: errors.length === 0 && (!strictDesignAudit || designWarnings.length === 0),
    errors,
    warnings,
    designWarnings,
    stats: {
      fileCount: Object.keys(files).length,
      scriptFileCount,
      errorCount: errors.length,
      warningCount: warnings.length,
      designWarningCount: designWarnings.length,
      durationMs: Date.now() - started,
      entryFile: resolvedEntry,
    },
  };
}
