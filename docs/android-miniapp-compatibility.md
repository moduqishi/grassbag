# Android 小程序入口与 Scripting 兼容边界

**这一版能做什么？** 打开一个确认过的本机小程序，传入参数，在全屏里试用，退出即结束。比如给同一个专注计时器传入不同的时长。它既不是免确认后台运行，也不会把文件或聊天数据藏进链接。

## 用同一个项目试两套参数

1. 在工坊新建 Scripting 项目，命名为「专注计时器」，用以下代码替换 `index.tsx` 并保存。项目名称要唯一。
2. 项目菜单 → **复制试用链接**。复制的是名称编码后的本机启动地址，不是安装包。需要分享项目时，先从菜单导出 `.scripting`，在另一台设备检查并保存副本。
3. 在链接后追加 `?minutes=25`；可从 Android 选择 GrassBag 打开，也可以在工坊「导入」粘贴链接。系统可能有其他应用处理同名 scheme；不要在 URL 中放令牌、私密记录或身份凭证。
4. 先核对本机项目和参数，然后点「隔离试用」。改成 `?minutes=40` 重试。确认页点取消不会启动项目。要使用项目已保存的数据，请回到工坊正常打开，而不是用试用链接。

```tsx
import { Script, Text, Button, VStack, useState } from "scripting"
export default function Timer() {
  const [n, setN] = useState(0)
  const minutes = Script.queryParameters.minutes ?? "25"
  return <VStack>
    <Text>{minutes + " 分钟 · 已完成 " + n + " 轮"}</Text>
    <Button title="记一轮" action={() => setN(n + 1)} />
  </VStack>
}
```

遵循 [Scripting 的 Script 约定](https://scriptingapp.github.io/guide/Script/Script)：`Script.createRunURLScheme("专注计时器", { minutes: "07" })` 生成的 URL 参数取回后是字符串，保留前导零。外部调用的 `Script.invocation.source` 为 `other`，`caller` 为 null；名为 `caller` 的普通参数不能改变来源。程序间 `Script.run` 的 JSON 类型传递和 `run_single` 的实例复用是不同协议，**不在此次支持范围内**。

- 仅匹配精确、唯一的本机应用名。名称最长 128 个 UTF-16 单元，链接最长 4096 个，至多 16 项，键长 1–64，值长最多 512。拒绝歧义路径、重复键、格式错误、控制字符、仅扩展或仅 Widget 入口；不会自动下载同名程序。
- 外部链接不可信。确认时复核项目实例和会话范围；临时聊天不接收此试用请求。URL 中的 `url`、`script`、`urls` 只是参数，不能把 `run` 变成远程导入。原有 `import_scripts` 仍走下载确认、检查、用户选择和保存副本流程。
- 试用复用主聊天的受限 Scripting 宿主，不注入真实网络、手机、会话、持久 KV、跨项目技能或已有授权；不启动常规运行器。它不是进程级安全沙箱，解释器资源限制仍需加强。Android 外部应用、系统链接选择器和剪贴板可能自行记录 URL。
- 同名匹配不证明作者或版本。确认前先核对接收设备的项目，不可信的脚本不要运行。禁用自动执行不代表所有第三方脚本安全。

## 兼容性矩阵

参考 [Scripting App Store 版本历史](https://apps.apple.com/us/app/scripting-ai-agent-tools/id6479691128) 的 3.2.2 条目、[官方开发模板](https://github.com/ScriptingApp/scripting-app-development)及公开文档。TestFlight 文档只作为差异线索。复测使用 [固定语料与复现命令](scripting-studio-audit.md)；不执行第三方脚本，链接交互使用自写计数器和模拟存储。

| 层次 | 已验证或已有路径 | 不能由此推断 |
|---|---|---|
| 语法 | 本轮重新解析开发模板 18/18、官方脚本 163/163、社区源码 664/664 | 不是完整 TypeScript 类型检查、所有语义一致或 845 个项目都可运行 |
| 导入 | 62 个社区包中 61 个能读，47 个无警告；48 个有应用入口、12 个仅 Widget 预览、1 个仅 Intent 源码 | 余下包的 `index.tsx` 为 0 字节且无可用入口，保持拒绝；另两个大包不在样本中 |
| 模块 | 三组语料静态具名导入有同名绑定 23/24、52/52、91/100。支持包内相对依赖，失败给出文件和位置 | 同名不是等价实现。类型名和运行期必须分开统计；远程依赖不自动下载，并非完整 npm / Node 运行时 |
| 系统 API | 已有受限设备能力和权限管理，`Widget.present` 可在 App 内预览 | 同名函数或 `Script.supports` 返回值不证明设备具有该系统能力。ControlWidget、AppIntent、实时活动的模拟对象不构成系统注册 |
| 入口和生命周期 | Android 系统链接、剪贴板、文件导入、主聊天全屏试用、工坊正常运行有不同权限边界 | 试用不是后台任务、桌面小组件、独立 APK、跨进程服务或第三方商店 |
| 持久化 | 副本分配独立 ID，版本冲突校验、代码比较，最近版本可在本进程还原 | 内存回滚不是跨重启备份；卸载还需验收文件、密钥、启动器和系统任务的清理。不能宣称跨设备数据可自动迁移 |

## 下一步验收顺序（未实现的功能）

1. **Android 固定入口。** 先用 [系统固定快捷方式](https://developer.android.com/develop/ui/views/launch/shortcuts/creating-shortcuts) 做本机单项目全屏启动。仅用户点按添加，按系统支持性和回调报告结果；身份绑定本机不透明安装 ID 和版本，改名可更新，删除即失效，重装不能劫持。冷启动、热启动、离线、重复点击、返回原会话都要实机验证。未认证的外链仍不得走可信快捷入口。
2. **小组件与操作。** [Android AppWidget](https://developer.android.com/develop/ui/views/appwidgets) 使用受限、可缓存的布局快照，而非在桌面上启动完整 Flutter 和 DSH；筛掉私密字段，提供占位、上次刷新与离线态。现有两个 [快捷设置磁贴](https://developer.android.com/develop/ui/views/quicksettings-tiles) 是应用级入口，不是任意脚本磁贴。后续用受管槽位绑定已审查动作，需解锁、可撤销、点击幂等；不为每个项目动态注册服务或高频轮询。
3. **创作与分发。** 手写或聊天生成 → 自测与错误定位 → 真机试用 → 比较并确认。包内应明确入口、最低宿主协议、依赖、资源上限与权限理由；发布前检查源码、资源和清单，不打包运行数据或密钥。后续引入规范化内容摘要和可信来源签名，区分同名、同内容与同作者；更新核对变更、权限增量和数据迁移，保留可回退快照并模拟崩溃恢复。
4. **长期使用。** 增加启动和恢复、焦点/键盘、TalkBack、动态字号、深浅色、存储不足、断网、权限撤回和整包卸载测试。不应为入口读取聊天记录或在后台唤醒模型。验收冷启动到首帧、交互卡顿和后台唤醒次数，不拿合成图当真机指标。
5. **随后迁移 Apple。** [WidgetKit 与 App Intents](https://developer.apple.com/documentation/appintents/widgets-live-activities-and-controls) 需要独立扩展目标、平台允许的视图和签名，跨目标共享数据须配置权限并限制内容。[Control Center](https://developer.apple.com/documentation/widgetkit/creating-controls-to-perform-actions-across-the-system) 与 [App Shortcuts](https://developer.apple.com/documentation/appintents/app-shortcuts) 是不同入口；系统版本和设备可用性分别判断。控制中心控件为 iOS 18+，不能等同 Android 磁贴或承诺旧系统支持。可复用的是项目身份、动作描述、权限、预览快照与结果，而非任意脚本直接驻留系统进程。

## 可复现验证

```sh
cd app
flutter test test/scripting_studio_flow_test.dart test/mini_app_dsh_contract_test.dart
```

验证覆盖真实 Flutter Shell 和 TSX 渲染、模拟 Android 传入载荷、取消、确认、交互、退出/重开、同名冲突、项目改变、临时聊天隔离、链接复制及普通导入不回归。没有在 Android 物理机上测系统 Intent 解析、启动器或系统服务，没有运行外部样本或连接在线模型。
