# GrassBag UI Adapter Layer & Mini-App Runtime Architecture (v1)

> **核心理念**：将「语义 UI 协议与布局契约」与「底层平台渲染后端」彻底解耦。GrassBag 自身跨端 UI（Android / iOS / iPadOS / macOS / Web）、DSH 服务端 SDUI 面板以及未来用户自建的小程序 / 原生应用，全部运行在同一套 **GrassBag UI 转接层（`app/lib/ui_adapter/`）** 之上。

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
        FutureSwift["未来可选：SwiftUI / AppKit / UIKit 全页原生后端（实现同一 GbUiRenderBackend 协议）"]
    end

    CoreUI --> Viewport
    CoreUI --> BackendIf
    Sdui --> Protocol
    MiniApp --> Protocol --> Runtime --> BackendIf
    BackendIf --> FlutterBackend
    BackendIf -. "可选扩展" .-> FutureSwift
    FlutterBackend --> NativeModal
```

---

## 2. 为什么彻底移除内嵌 `AppKitView` / `UiKitView`？

1. **macOS `AppKitView` 冲突**：在 Impeller Metal 渲染下，内嵌 `AppKitView` 无法随 `SingleChildScrollView` / `ClipRRect` / `GrassBagSheet` 正确裁剪，会穿透浮动顶栏和弹窗，且 Swift AutoLayout 与 Flutter frame 布局互相冲突导致错位和挤压。
2. **iOS `UiKitView` 撕裂液态玻璃**：列表/设置页内每一个 `UiKitView` 都会强制 Impeller 拆分 `CAMetalLayer` 叠加层，破坏 `liquid_glass_widgets` 背景折射采样并引起掉帧与闪烁。
3. **转接层原则**：
   - **所有页面内组件**（开关、滑块、分段器、按钮、卡片、列表、表单、图表、标签页、空状态）一律走 `GbUiRenderBackend` 纯 Flutter Impeller 高保真渲染（按平台自适应尺寸、字重、圆角、触感与动效，零 PlatformView 混排）。
   - **系统级原生能力**仅用于非内嵌模态或窗口级能力：macOS 顶部系统菜单栏（`PlatformMenuBar`）、窗口拖动/缩放、系统文件选择与保存（`NSOpenPanel`/`NSSavePanel`/`PHPicker`）、系统分享、Keychain、Vision QR、PDFKit、Bonjour/mDNS 与系统右键菜单/确认弹窗（可选开关）。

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
  - 宿主与 AI 能力桥：`dsh_prompt`（直接将上下文发往当前 DSH 对话执行）、`sdui_action`（调用已连接主机的 DSH 插件动作）、`open_host_settings`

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
用户既可以通过可视化 JSON 编辑器实时热预览/导入/导出，也可以在「小程序中心」一键唤起 GrassBag AI 根据自然语言需求直接生成并安装原生小程序。

---

## 5. 本机 DSH Desktop 与 iOS 局域网零摩擦发现

1. **macOS 关闭 App Sandbox**：支持直接读取 `~/.dsh/gbridge-runtime.json` 与 `~/.dsh/gbridge-lan-token`，同时解锁完整本机 POSIX PTY 终端。
2. **多通道自动发现**：
   - `dsh-gbridge` 启动 LAN 桥时写入非敏感运行描述 `~/.dsh/gbridge-runtime.json`（含 `port` / `pid` / `surface` / `hostName` / `bridgeVersion`）。
   - macOS 探测顺序：`gbridge-runtime.json` 实际端口 → `3081..3085` → `3080` → Bonjour `_grassbag._tcp.`；先调免鉴权 `/plugins/events?probe=1` 识别服务身份，再用 `~/.dsh/gbridge-lan-token` 校验 `/gbridge/v1/ping`：
     - 校验返回 `200` → **零配置自动建连**；
     - 发现服务但令牌不匹配（`401`）→ 明确进入「已发现本机 DSH Desktop · 待授权」引导态，支持一键粘贴令牌/链接或授权页登录，绝不死循环报错。
3. **iOS / iPadOS 发现增强**：修正 `NSBonjourServices` 声明 `_grassbag._tcp`，在 Swift 侧接入 `NetServiceBrowser` + `/plugins/events?probe=1` 探针，毫秒级发现局域网内任意端口的 DSH Desktop。
