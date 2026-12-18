# iOS 操作手机能力指南（OpenMinis 三层架构：原生桥 + 快捷指令 + iCTRL）

GrassBag iOS 端参考 **OpenMinis** 三层方案补齐手机操作能力，在严格遵守 iOS 沙盒边界与 **fail-closed 安全护栏（SafetyGate）** 的前提下，分层提供免配置原生能力与跨应用 UI 操控能力。

---

## 三层架构总览

| 层级 | 能力范围 | 是否需要启动 iCTRL | 对应核心模块 |
| :--- | :--- | :--- | :--- |
| **L1：零配置原生框架桥** | URL Scheme / Deep Link 唤起第三方 App、剪贴板读写、设备屏幕尺寸/方向/电量读取、EventKit 日历与提醒事项（优雅处理未授权）、本地通知 | **不需要（开箱即用）** | `app/ios/LocalPackages/GrassBagIosContainer/Sources/GbIosPhoneControlBridge.swift`<br>`IosRuntimeController` (`/v1/phone-control`) |
| **L2：iOS 快捷指令联动** | 通过 `shortcuts://run-shortcut?name=<name>&input=text&text=<payload>` 触发用户自定义快捷指令，实现跨 App 自动化与定时联动 | **不需要（开箱即用）** | `GbIosShortcutUrlBuilder` / `IosShortcutUrlBuilder` / `buildShortcutUrl` |
| **L3：跨应用 UI 操控（OpenMinis/iCTRL & WDA）** | 截屏（`screenshot`）、无障碍 UI 树（`ui_tree` / `hierarchy`）、点击/双击/长按/滑动/输入文本/实体按键、按 Bundle ID 启动 App、打开 URL | **需要本机常驻 iCTRL Runner** | `app/lib/services/ios_ictrl_client.dart`<br>`runtime/shims/ios/ios-phone-control-bridge.mjs` |

---

## 一、零配置原生能力（无需 iCTRL）

只要运行在 GrassBag iOS 端，以下能力即可直接调用：

1. **快捷指令联动（Shortcuts）**：
   - 构造严格 RFC-3986 百分比编码的 `shortcuts://run-shortcut?name=...&input=text&text=...` 链接，阻断 `&`、`=`、`#`、控制字符与协议前缀注入。
   - 在主线程通过 `UIApplication.shared.open` 唤起系统「快捷指令」App。
2. **安全 Deep Link / URL Scheme**：
   - 仅放行白名单协议（`https:`、`http:`、`shortcuts:`、`maps:`、`calshow:`、`mobilenotes:`、`x-apple-reminderkit:` 等），默认 fail-closed 拦截 `javascript:`、`file:`、`data:`、`vbscript:`、`itms-services:` 等危险协议。
3. **剪贴板 & 设备信息**：
   - `clipboardRead` / `clipboardWrite`（`UIPasteboard.general`）。
   - `deviceInfo` 返回逻辑尺寸（`logicalWidth` / `logicalHeight`）、物理像素尺寸（`physicalWidth` / `physicalHeight`）、缩放倍率（`scale`）、屏幕方向（`orientation`）、电量与低电量模式，直接供 `iCTRL` 坐标归一化使用。
4. **日历与提醒事项（EventKit）**：
   - 调用前先检测 `EKEventStore.authorizationStatus`，未授权时返回结构化 `authorized: false` 与中文设置引导，绝不崩溃或阻塞。

---

## 二、OpenMinis / iCTRL 一键配对与启用步骤

由于 iOS 沙盒限制普通 App 无法跨应用点击，如需跨应用截屏、读取无障碍 UI 树及模拟手势，请按以下步骤启用 **iCTRL**（兼容 WDA XCUITest Runner）：

1. **部署并启动 iCTRL Runner**：
   - 通过 Xcode 或 SideStore 在同一台 iOS 设备上启动 `OpenMinis/iCTRL` XCUITest Runner。
   - Runner 默认监听本机回环地址：`http://127.0.0.1:8200`（JSON-RPC 2.0 端点 `POST /rpc`）。
2. **复制配对令牌（Pairing Token）**：
   - 在 iCTRL 界面获取本次会话的配对 Token。
   - 客户端请求会自动携带 `Authorization: Bearer <token>` 与 `X-iCTRL-Token: <token>` 请求头。
3. **检测连接与握手状态**：
   - 调用 `health()` / `status()` / `skill()` 探测服务可达性与配对状态。
   - 若 iCTRL 未启动，客户端不会抛出未捕获异常，而是优雅降级并返回清晰中文引导，同时 L1/L2 原生能力仍可正常使用。

---

## 三、安全护栏（SafetyGate，fail-closed）

与 Android `SafetyGate` 保持一致，所有变更类/导航类调用均经过内置安全门控：

- **硬拦截（Block）**：
  - 危险 URL 协议：`javascript:`、`file:`、`data:`、`vbscript:`、`blob:`、`about:`、`itms-services:`、`ftp:`、`ssh:` 等。
  - 金融/支付/系统设置 Bundle ID：`com.apple.Passbook`、`com.apple.Preferences`、`com.alipay.iphoneclient`、主流银行 App 及包含 `mobilebank` / `ebank` / `unionpay` / `wallet` / `alipay` 的包名。
  - 非本机回环地址的 iCTRL 端点（默认 `allowNonLoopback = false`，防 SSRF）。
- **高风险二次确认（RequireConfirm -> fail-closed）**：
  - 检测到支付、转账、下单、密码、验证码、删除、卸载、发送消息等中英文高风险关键词，或操控微信/QQ/短信/Telegram 等通讯应用时，必须通过 `onConfirmHighRisk` 确认钩子。
  - 若未配置确认钩子、用户拒绝或回调异常，统一按 **fail-closed** 原则自动拦截并写入审计日志。

---

## 四、快速调用示例

### Dart（`app/lib/services/ios_ictrl_client.dart`）

```dart
final client = IosIctrlClient(
  config: const IosIctrlConfig(
    baseUrl: 'http://127.0.0.1:8200',
    pairingToken: '<your-pairing-token>',
  ),
  safetyGate: IosPhoneSafetyGate(
    onConfirmHighRisk: (decision) async {
      // 弹出人工确认卡片后返回 true/false
      return false;
    },
  ),
);

final status = await client.status();
if (status.data?.reachable == true && status.data?.paired == true) {
  final shot = await client.screenshot();
  final tree = await client.uiTree(maxDepth: 6);
  await client.tap(0.5, 0.5, metrics: metrics, normalized: true);
}
```

### Node / DSH Shim（`runtime/shims/ios/ios-phone-control-bridge.mjs`）

```js
import {
  createIosIctrlClient,
  createIosNativePhoneBridge,
} from './ios-phone-control-bridge.mjs';

const nativeBridge = createIosNativePhoneBridge();
const info = await nativeBridge.deviceInfo();
await nativeBridge.runShortcut({ name: '每日简报', inputText: 'GrassBag' });

const ictrl = createIosIctrlClient({ pairingToken: '<token>' });
const st = await ictrl.status();
```
