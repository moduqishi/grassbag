# GrassBag UI Adapter Layer & Mini-App Runtime Architecture (v1)

> **核心理念**：将「语义 UI 协议与布局契约」与「底层平台渲染后端」彻底解耦。GrassBag 自身跨端 UI（Android / iOS / iPadOS / macOS / Web）、DSH 服务端 SDUI 面板以及用户自建的小程序以渐进方式接入同一套 **GrassBag UI 转接层（`app/lib/ui_adapter/`）** 之上。

---

## 1. 分层架构总览

```mermaid
flowchart TB
    subgraph Apps["上层页面与扩展"]
        CoreUI["GrassBag 核心页面（对话 / 抽屉 / 工作台 / 设置 / 终端）"]
        Sdui["DSH 服务端 SDUI 扩展面板 (/gbridge/v1/sdui)"]
        MiniApp["用户自定义小程序 / AI 生成原生应用 (GbMiniAppPackage v1)"]
    end

    subgraph Adapter["GrassBag UI 转接层 (app/lib/ui_adapter/)"]
        Protocol["ui_protocol.dart\n声明式节点 IR (GbUiNode) + 动作管线 (GbUiAction) + 应用清单"]
        Runtime["mini_app_runtime.dart + ui_expression.dart\n响应式局部状态、模板求值、多页导航栈、宿主能力桥"]
        Viewport["ui_viewport.dart\n统一视口/断点/防挤压几何 + macOS 统一 28pt 标题栏契约"]
        BackendIf["ui_backend.dart\n抽象渲染后端接口 (GbUiRenderBackend)"]
    end

    subgraph Backends["可插拔渲染后端"]
        FlutterBackend["flutter_impeller_backend.dart (v1 主后端)\nAndroid Kyant Liquid Glass + Apple HIG 纯 Flutter Metal 自绘（零内嵌 PlatformView）"]
        NativeModal["系统级模态/窗口桥（非内嵌）\nPlatformMenuBar / NSOpenPanel / PHPicker / Share / Keychain / Vision QR / Bonjour"]
        Surface["surface_tree.dart + surface_host.dart\n整页呈现协议 GbPageBackend"]
        AppleSwift["SwiftUI / AppKit / UIKit 原生页面宿主"]
    end

    CoreUI --> Viewport
    CoreUI --> BackendIf
    Sdui --> Protocol
    MiniApp --> Protocol --> Runtime --> BackendIf
    BackendIf --> FlutterBackend
    CoreUI --> Surface
    MiniApp --> ScriptingEngine --> Surface
    Surface --> AppleSwift
    Surface --> FlutterBackend
    FlutterBackend --> NativeModal
```

---

## 2. SwiftUI 页面后端（迁移第二阶段，Surface 通道 v1）

这里有两种不同的协议，不能把它们混用。公开的 `ui_protocol.dart` 是小程序作者的输入格式；`surface_tree.dart` 是求值之后、平台之间的内部呈现格式，不修改现有脚本或存储格式。`GbUiRenderBackend` 仍有 Flutter Widget 参数，不能用于跨语言传输。`GbPageBackend` 负责整页宿主，不为开关、滑块或每个列表行各建一个 PlatformView。

### 运行路径与回退

1. `main.dart` 的 `GbPageRoot` 在 Apple 上握手一次，匹配 `dev.grassbag/surfaces/v1` 的版本与类型集合。现有「使用 Apple 系统原生组件」开关控制选路。构建时设置 `--dart-define=GRASSBAG_APPLE_SURFACES=false` 可独立关闭页面试点。Android 与 Web 不探测 Apple 通道。
2. 原 `ScriptingEngine` 负责解析、Hook、闭包、权限和宿主 API。`GbMiniAppHostRunner` 把 **已求值** 的 VNode 交给 `ScriptingSurface.compile`。Android 用同一树投影回现有 GrassBag 控件；Apple 由 `GbSwiftBackend` 在有界页面内安装一个 SwiftUI 根，iOS/iPadOS 用 `UIHostingController`，macOS 用 `NSHostingView`。页面滚动、输入、焦点、辅助功能和动画由系统处理。Flutter 仍拥有宿主页面路由、浮动胶囊与未迁移区域。
3. `GBSurfaceFactory` 和 `GBFrame` 源码在 `app/apple/`，由两个 Runner 共同编译。SDK 支持且系统为 26+、启用液态档时，按钮使用系统 `.glass` 或 `.glassProminent`。旧系统（最低 iOS/iPadOS 15，macOS 12）用原生有边框按钮与系统材质。增强对比度、降低透明度或纯色档使用不透明卡片。普通内容不是悬浮工具层，避免对每张卡片或每行叠加玻璃。
4. 未实现的标签、未知属性、无界空间、重复身份、过大树、版本不匹配、禁用或握手/应用失败按整页回退，而不是吞掉一个按钮或权限入口。**这不是 Apple 全 App 纯原生模式**。新增脚本标签时必须同时补语义映射、Swift 解码与展示、Android 等价性和交互测试。

### 协议与成本

- 身份由父路径、控件类型与显式 key 组成；无 key 用稳定位置，动态列表应提供 key。单页最多 512 节点、深度 32，文本预算 131072 UTF-16 单元，输入事件最大 32768 单元。
- 全量快照：`version, token, revision, ack, style, tree`；节点：`id, kind, props, events, children`。结构不变只发变化节点的 `props`；结构变化或出现背压则发最新快照。空闲无轮询，不传截图、像素、脚本源码、路由字符串或可执行对象。只有显示内容和可交互值会经过进程内通道，应按敏感数据处理，不记录快照或输入。
- 事件：`version, token, revision, seq, id, event, value`。Dart 端按现存闭包表和控件类型校验，拒绝无效范围、重复、过期、失效页面、禁用节点和后台路由。宿主注销后断开处理器，释放 Swift 侧树。Swift 只接受相邻属性补丁或更新的完整快照，验证成功后才替换旧树。
- 实测样例，不代表设备功耗或时延：空白 TSX 模板实际生成 13 个节点；Flutter 测试的 iOS/macOS 平台分支分别编码 1915/1921 字节，切换高性能开关只更新两个节点（411 字节）。静止推进 5 秒未产生新 UI 帧消息。使用 StandardMessageCodec 只计消息体，模型、主机名称或模板版本会影响长度。

### 接入矩阵

| 入口 | 当前路径 | 仍需迁移 / 保护条件 |
| --- | --- | --- |
| `mini_app_runtime.dart`，全屏 Scripting | 下列 26 个标签的受支持属性组合可落到同一 SwiftUI 宿主，包含默认 TSX 模板 | 复杂导航目的地、toolbar、sheet、图表、WebView、富文本、特殊布局/样式及多行编辑保持原兼容路径 |
| `settings_page.dart`，设置根导航与双栏左侧 | SwiftUI 搜索、账号/主机两个独立入口、动态清单、过滤、选中态、无匹配清空、原路由 | 顶栏仍为 Flutter；详情以独立右栏或手机新页面为边界，见下列各项 |
| `all_features_page.dart`，全部功能 | SwiftUI 分组网格，3 组 12 个 Apple 入口，共用能力检查、徽章和原回调 | 打开终端或对话详情的按钮已接入，不等于目标页已原生化 |
| `dsh_settings_surface.dart`，通用与对话、智能体与终端设置 | 手机、双栏分别以 SwiftUI 呈现权限、角色、回车发送、插话/排队、代码换行、折叠过程、日志开关和命名空间入口，复用 App 控制器和高权限确认 | 其他设置详情（包括外观交互预览、模型渠道、登录、权限中心、MCP、插件、备份等）仍为原布局；这里的终端是设置，不是 PTY |
| `schema_surface.dart`，DSH 命名空间编辑器、JSON 根表单、单面板 SDUI 根表单 | 复用 `SchemasteryForm` 的归一化和草稿、保存、脏状态。支持普通文本、布尔、已有选中值的封闭枚举、简单动态选项、有限区间滑块、只读项和一级嵌套 | 原始 JSON、凭据、自由输入数字、复杂结构、校验/保存失败保留在原编辑器。内联/多面板表单和自定义验证不拆成多个平台视图 |
| `declarative_surface.dart`，全屏 JSON 小程序 | 表达式、条件、循环、绑定字段、选项、数值、按钮、文本、指标、卡片和进度等基本组合映射到同一树。保留原控制器与动作确认 | 不支持的属性、图表、富文本、多行、复杂布局、嵌套绑定等整页兼容。Android 仍用原声明式 GrassBag 后端；不是全量 JSON 组件集 |
| `sdui_surface.dart`、`sdui_extensions_page.dart`，诊断与扩展 | 使用同一投影器的**字面量**模式：主机诊断排版、指标、键值与复制、提示、进度、动作、面板选择和刷新。动作与参数留在 Dart | SDUI 不执行小程序模板。复杂图表、Markdown、差异、可折叠卡片和嵌在聊天里的 SDUI 暂用原渲染器；下拉手势依赖系统支持，顶栏另有刷新入口 |
| `mini_app_studio_ide.dart`、桌面小组件预览 | 仍用编辑器或内嵌预览 | 避免将原生滚动宿主嵌入任意滚动和裁剪容器 |
| `composer_bar.dart`、`composer_editor.dart` | 主输入栏的普通多行编辑区：iOS/iPadOS 为 UITextView，macOS 为 NSTextView；选区、滚动、组合输入、撤销和高度测量交给系统 | 输入栏工具条、附件、审批、发送按钮、全屏编辑器仍由 Flutter 管理；引用、命令、反引号等富输入整块回退 |
| `grassbag_shell.dart`、`turn_outline_surface.dart` | 「提问大纲」使用单个 SwiftUI 页面，提问、回复首行、改动数、状态、当前选中、加载更早和原定位回调 | 超过 160 条及不兼容内容整体保留惰性 Flutter 列表。不为每个气泡分配平台视图 |
| `chat_empty_state.dart`、`turn_process_widget.dart`、主会话滚动区 | 主聊天流、代码块、完整 Markdown、选择和工具审批仍为 Flutter | 迁移前保留虚拟滚动、流式增量、链接安全、审批边界及消息锚点。提问大纲不是完整时间线 |
| `terminal_page.dart` | xterm/Flutter 负责终端，原生桥接提供 PTY | 需要独立终端后端，不把 ANSI 字节流当普通文本树；验键盘控制键、复制、选区、会话和断线恢复 |
| 应用级外壳、弹层和独立控件 | 已有系统菜单/弹窗与 Flutter 路由混合 | 逐页替换；目前不是全局替换 `GbUiRenderBackend`，不把兼容分支计为 SwiftUI 覆盖 |

**TSX 标签（26 个）**：NavigationStack、NavigationView、List、Form、ScrollView、VStack、HStack、Section、MetricGrid、HeroCard、MetricCard、Text、Label、Image（系统符号）、Button、Toggle、Stepper、Slider、TextField（单行）、SecureField、SearchBar、Divider、Spacer、ProgressView、Picker（简单选项）、CodeBlock。它们映射到 23 种内部节点（含主应用 item）。简单页面布局共享一个纵向滚动根；不是逐项复刻 SwiftUI 的全部导航或样式语义。

### 第二阶段的状态与保护边界

- 宿主探测和开关不变。新增 `refresh` 仅可由有对应处理器的页面根发出，不能携带参数。旧版 Runner 不认识新事件时拒绝整页并恢复原生前的兼容路径。
- 单次动作确认在现有解析器消费；直接执行和批处理子步骤保留独立确认。面板动作在确认和请求期间禁用，替换页面后旧响应不应污染新页面。动态选项只传展示项与本地索引，不传值表。
- 只有明确声明为整页的表单使用独立滚动宿主。敏感字段、未知属性、原始 JSON、对象联合/字典/数组交给现有完整编辑器。隐藏值不投影，仍随原始值按原规则合并。只读不绑定写事件；主机切换、写入权限撤回或并发版本变化会阻止命名空间保存。保存失败仍在同一份草稿上显示完整报错，不把原始错误交给 Swift。
- 后续按设置页拆分剩余复杂详情和 SDUI，再做 Markdown 安全链接/选区与增量流；终端需保留 VT/PTY 语义，不用普通文本模拟。
- 第二阶段复核：用两台/两窗口修改同一测试命名空间，确认旧版本写入被拒、草稿不丢；切换「回车发送」、切回开关、进入只读命名空间；验证取消/批准一次确认；打开离线及联网主机诊断执行刷新、复制、切换面板。下列自动化不替代真实联网主机、Apple 手势或能耗测试。

### 第三阶段：聊天正文入口和编辑器

- 复用页面协商与原生偏好。Runner 必须额外声明 `editorVersion: 1`，可用 `--dart-define=GRASSBAG_APPLE_COMPOSER=false` 单独关闭。Android/Web 不建编辑宿主。旧 Runner、禁用、初始化失败、65,536 UTF-16 单元以上的文档或特定富输入保留整块原编辑器；切换时保留控制器、草稿和焦点，不把引用占位符当普通文字发出。原生正在组合的文字不会因 @ 等触发符被换掉。兼容编辑器已经获得焦点时，等待失焦而非抢占输入法。
- 文档通道 `dev.grassbag/surfaces/v1/editor/<id>` 从不接收主机、令牌凭证、路径、会话 ID 或可执行指令。独立的本地 `token` 标识一个编辑器，`epoch` 隔离发送后清空和失败恢复，`seq` 去重；保留原会话代际对新会话、临时模式及正常 ID 晋升的判定。原生提供 UTF-16 文本、选区、marked range 及受限快捷动作；不在键入时从 Flutter 回写同一份文本。焦点、样式、行数更新不替换文档。只有实际高度变化才更新布局，不把键盘帧通过通道再转发一次。`_ComposerHeightReporter` 与原有键盘避让保持唯一布局路径。
- 发送、插话、审批、模型、粘贴附件和草稿仍执行原控制器。临时模式不启用系统自动纠错/拼写辅助，支持时关闭 Writing Tools。切换后拒收旧事件；关闭时擦除文档、专用撤销栈、频道和引用。不声称系统输入法、剪贴板、服务提供商或 OS 内存绝对无留存。
- 大纲只投影展示内容（提问最多 160 个字素、回复预览最多 96 个字素），不传原会话和消息 ID；页面内用不透明标识映射回原回调。滚动定位仍由原 `_jumpToTurnById` 处理；切换会话时关闭旧大纲。
- 复核时务必包含：临时聊天首次输中文→发送→回复、失败恢复、410、旧桥、重连、退出后撤销；拼音多候选、选区含 emoji、粘贴多行/图片、硬件修饰键、@ 引用和命令、展开编辑器、键盘交互下拉、手势列表不抢焦点。验证大纲「更早」前插、生成中更新、错误与当前轮、跳转和临时模式退出。真实 iPhone、iPad 分屏、外接键盘及 VoiceOver 不能由模拟通道验证。

### 复核

从 `app/` 执行：

```sh
flutter analyze --no-pub
flutter test --no-pub test/native_surface*_test.dart test/chat_keyboard_avoidance_test.dart test/temporary_chat_mode_test.dart
flutter build macos --debug --no-pub
flutter build ios --debug --no-codesign --no-pub
```

在已安装 Xcode 和 Flutter 的 Apple Silicon Mac 上可独立复核 Swift 协议与离屏 AppKit 宿主（不启动 GrassBag，不访问主机）：

```sh
D=$(mktemp -d)
F="$(dirname "$(which flutter)")/cache/artifacts/engine/darwin-x64/FlutterMacOS.xcframework/macos-arm64_x86_64"
xcrun swiftc -swift-version 5 apple/GbSurfaceWire.swift apple/tests/main.swift -o "$D/wire"
"$D/wire"
xcrun --sdk macosx swiftc -swift-version 5 -target arm64-apple-macosx12.0 \
  -sdk "$(xcrun --sdk macosx --show-sdk-path)" -F "$F" -framework FlutterMacOS \
  -Xlinker -rpath -Xlinker "$F" apple/GbSurfaceWire.swift apple/GbSurfaceFactory.swift \
  apple/GbComposerFactory.swift apple/tests/MacSmoke.swift -o "$D/smoke"
"$D/smoke"
```

设备验收：在 iPhone、iPad 分屏、macOS 窗口分别打开新建 Scripting 模板，切换开关和计数、输入中文组合串、测试撤销/提交/关闭键盘、返回再打开；设置搜索“深色”进入外观、返回清空；“全部功能”核对终端和对话详情等真实路由。切换深浅色、动态字号、VoiceOver、降低透明度，验证滚动、浮层遮挡、命中、窗口缩放和切换原生开关。用 Instruments 对比相同输入的帧时间、卡顿、CPU/GPU、内存及能耗。Flutter 测试的系统端是模拟通道；离屏 AppKit 测试覆盖实际宿主和编解码器，但不能代替 iOS 真机与 macOS 手势验收。

参考：[UITextInput markedTextRange](https://developer.apple.com/documentation/uikit/uitextinput/markedtextrange)、[NSTextInputClient](https://developer.apple.com/documentation/appkit/nstextinputclient)、[Apple UIHostingController](https://developer.apple.com/documentation/swiftui/uihostingcontroller)、[NSHostingView](https://developer.apple.com/documentation/swiftui/nshostingview)、[Liquid Glass](https://developer.apple.com/documentation/swiftui/applying-liquid-glass-to-custom-views)、Flutter [iOS 平台视图](https://docs.flutter.dev/platform-integration/ios/platform-views) 与 [macOS 平台视图限制](https://docs.flutter.dev/platform-integration/macos/platform-views)。

---

## 3. 防挤压响应式布局契约（`GbViewportMetrics`）

| 维度 | 契约规则 | 目的 |
| :--- | :--- | :--- |
| **macOS 标题栏统一基线** | 非全屏下窗口顶部统一预留 `28pt` `GbMacWindowTitlebarStrip`（全屏自动归 `0pt`），所有页面内容与顶栏从同一基线起算 | 彻底消除红绿灯水平挤压、标题偏心与 `build()` 内 `findRenderObject()` 错位 |
| **左侧栏常驻阈值** | `width >= 820 && height >= 480`（或折叠屏 `>= 720 && >= 640`）；侧栏宽 `[240, 320]` | 保证主聊天画布与悬浮输入舱永远拥有 `>= 480pt` 舒适宽度 |
| **三栏同时展开阈值** | `width >= 1140`（侧栏 + 聊天 + 右侧工作台同时可见） | 避免在 `980pt` 把聊天列挤成 `320pt` 窄条 |
| **设置双栏阈值** | `width >= 860 && height >= 480`，左栏宽 `(width * 0.30).clamp(256, 310)` | 右侧详情区永远保有 `>= 550pt`，表单与分段器不再挤压 |
| **桌面/iPad 弹窗宽度** | `(width - 48).clamp(320, wide ? 680 : 540)` | 小窗口下弹层不溢出屏幕 |
| **窗口最小尺寸** | macOS `MainFlutterWindow.minSize = 600 × 560` | 杜绝极端缩小导致界面崩坏 |

---

## 4. 声明式 UI 转接协议 (`GbUiProtocol v1`) 与小程序包格式

### 4.1 支持的节点类型（28+ 原子与复合组件）
- **布局与控制流**：`column`、`row`、`wrap`、`grid`、`stack`、`scroll`、`spacer`、`divider`、`if`、`for_each`
- **容器与展示**：`card`、`section`、`tabs`、`list_tile`、`text`、`markdown`、`code_diff`、`metric`、`kv_list`、`progress`、`badge`、`alert`、`table`、`chart`、`empty_state`
- **交互控件**：`button`、`actions`、`switch`、`slider`、`segmented`、`text_field`、`chips`、`schema_form`

### 4.2 响应式表达式与动作管线
- **安全模板求值**（`ui_expression.dart`，零 `eval`）：支持 `{{state.key}}`、`{{item.title}}`、`{{index}}`、`{{state.a == 'x'}}`、`{{state.count > 0}}`、`{{!state.done}}`、`{{state.items.length}}` 等只读安全表达式。
- **内置动作类型**（`GbUiAction`）：
  - 本地状态：`set_state`、`toggle_state`、`increment`、`append_item`、`remove_item`、`reset_state`
  - 导航与交互：`navigate`、`pop`、`toast`、`copy`、`open_url`、`confirm`
  - 宿主与 AI 能力桥：`dsh_prompt`（请求将普通消息交给当前 DSH 对话，需 AI 权限；未确认接收时终止所在批次及其外层批次，不自动复制或重发）、`sdui_action`（调用已连接主机的 DSH 插件动作）、`open_host_settings`

### 4.3 小程序清单 (`GbMiniAppPackage v1`)
```json
{
  "schemaVersion": 1,
  "id": "my-native-tool",
  "name": "我的原生小工具",
  "subtitle": "由 GrassBag UI 转接层原生渲染",
  "icon": "sparkles",
  "accent": "teal",
  "initialPage": "home",
  "initialState": { "count": 0, "query": "" },
  "pages": {
    "home": {
      "title": "首页",
      "body": { "type": "column", "gap": 12, "children": [] }
    }
  }
}
```
可以通过可视化 JSON 编辑器预览、导入和导出，也可以在「小程序与应用工坊」描述需求，由 AI 生成候选版本。检查代码、诊断与权限后再决定是否保存和运行，详见 [工坊工作流和兼容性](scripting-studio-audit.md)。

---

## 5. 本机 DSH Desktop 与 iOS 局域网零摩擦发现

1. **macOS 关闭 App Sandbox**：支持直接读取 `~/.dsh/gbridge-runtime.json` 与 `~/.dsh/gbridge-lan-token`，同时解锁完整本机 POSIX PTY 终端。
2. **多通道自动发现**：
   - `dsh-gbridge` 启动 LAN 桥时写入非敏感运行描述 `~/.dsh/gbridge-runtime.json`（含 `port` / `pid` / `surface` / `hostName` / `bridgeVersion`）。
   - macOS 探测顺序：`gbridge-runtime.json` 实际端口 → `3081..3085` → `3080` → Bonjour `_grassbag._tcp.`；先调免鉴权 `/plugins/events?probe=1` 识别服务身份，再用 `~/.dsh/gbridge-lan-token` 校验 `/gbridge/v1/ping`：
     - 校验返回 `200` → **零配置自动建连**；
     - 发现服务但令牌不匹配（`401`）→ 明确进入「已发现本机 DSH Desktop · 待授权」引导态，支持一键粘贴令牌/链接或授权页登录，绝不死循环报错。
3. **iOS / iPadOS 发现增强**：修正 `NSBonjourServices` 声明 `_grassbag._tcp`，在 Swift 侧接入 `NetServiceBrowser` + `/plugins/events?probe=1` 探针，毫秒级发现局域网内任意端口的 DSH Desktop。
