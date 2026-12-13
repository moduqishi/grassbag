# Android 小程序入口与 Scripting 兼容边界

**先选入口。** 要从桌面继续使用本机小程序和已保存的数据，选择「添加到桌面」。要带参数临时体验，不动原来的记录，选择「复制试用链接」。两者都不会自动安装或在后台执行脚本。

## 从 Android 桌面打开已保存的项目

桌面入口和试用链接不通用。**桌面入口打开工坊里这一版小程序，用这份项目自己的本机数据。** 试用链接每次先核对名称与参数，使用空白、退出即丢弃的隔离存储。

1. 在普通对话里创建并审核保存一个离线 TSX 项目。示例要求：做一个「每日记录」，用 `Text` 和 `Button` 显示次数并加一，只用 `Storage.get/set` 存次数，不申请其他权限。也可用自己编写并保存的同类项目。
2. 工坊 → 项目更多操作 → **添加到桌面**。看清显示名称、本机存储和版本说明，点 **继续添加**，然后在系统桌面确认。取消不会创建快捷方式。[系统接受请求](https://developer.android.com/reference/android/content/pm/ShortcutManager#requestPinShortcut(android.content.pm.ShortcutInfo,%20android.content.IntentSender))不表示桌面已经放置图标；部分默认桌面不支持固定，请仍从工坊打开。
3. 从桌面图标打开全屏项目，记一次、返回，再从工坊或图标打开，次数应相同。Android 返回键回到之前的 GrassBag 页面。已有全屏项目或弹窗时不会叠加启动第二个实例；先处理当前界面再重试。
4. **修改或删除后旧图标失效。** 编辑、重命名、回滚后请重新核对并添加；若手机留下变灰图标，可手动移除。仅移除桌面图标不删除项目、数据或权限。

**本版边界**

- [Android 8 及以上的系统固定快捷方式](https://developer.android.com/develop/ui/compose/system/shortcuts/creating-shortcuts)，在支持的启动器上由用户发起。它不是独立 APK、小组件、后台任务、动态快捷菜单或应用市场。
- 限本机已保存、非内置、非导入副本、有主入口的 Scripting 项目；声明和可识别权限至多为本机键值存储。含 AI、设备等权限的完整开发模板不显示此入口。临时聊天不接受添加或打开请求。权限检查不会自动授权。
- 使用正常全屏运行器和项目 ID 对应的 Storage，而不是试用副本。仅提供离线导航、基本脚本信息、项目内存储和受限视图。不能读取共享存储、密钥或聊天，不能调用主机、网络、文件、通知或其他项目的 Skill；静态检查不等于所有脚本都能运行。动态遇到受限组件会提示回工坊。GrassBag 本身仍按原有启动流程恢复前台状态和预热本机引擎。
- 固定目标是没有对外导出的 Android Activity。它先核对系统已固定且启用的项目，再交给本进程中 60 秒内有效、只取一次的槽位。系统标识由本机项目 ID 和所选版本摘要组成，不携带源码、启动参数、对话或主机凭证；桌面会看到用户确认的项目名及图标。导入、普通 URL、分享和通知不能代替该槽位。打开前再次核对唯一项目、内容摘要、版本、权限和当前会话；重复或过期请求不重放。
- 真机验收：启动器支持与不支持、系统确认与取消、冷启动和后台恢复、短时连点、不同项目、返回原草稿、权限撤回、内容更新、删除与同名重建、系统还原后旧入口。各厂商启动器可能有不同提示与清理策略，Flutter 模拟通道和 SDK 编译不能代替真机验收。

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
| 入口和生命周期 | Android 固定入口、系统链接、剪贴板、文件导入、主聊天全屏试用、工坊正常运行有不同权限边界 | 试用不是后台任务、桌面小组件、独立 APK、跨进程服务或第三方商店 |
| 持久化 | 副本分配独立 ID，版本冲突校验、代码比较，最近版本可在本进程还原 | 内存回滚不是跨重启备份；卸载还需验收文件、密钥、启动器和系统任务的清理。不能宣称跨设备数据可自动迁移 |

## 下一步验收顺序

1. **Android 桌面实测。** 在不同启动器核对上面的真机清单，尤其是取消、后台恢复、请求仅一次和旧图标失效。先验证基本入口，再按权限逐项放开能力。
2. **小组件与操作。** [Android AppWidget](https://developer.android.com/develop/ui/views/appwidgets) 使用受限、可缓存的布局快照，而非在桌面上启动完整 Flutter 和 DSH；筛掉私密字段，提供占位、上次刷新与离线态。现有两个 [快捷设置磁贴](https://developer.android.com/develop/ui/views/quicksettings-tiles) 是应用级入口，不是任意脚本磁贴。后续用受管槽位绑定已审查动作，需解锁、可撤销、点击幂等；不为每个项目动态注册服务或高频轮询。
3. **创作与分发。** 手写或聊天生成 → 自测与错误定位 → 真机试用 → 比较并确认。包内应明确入口、最低宿主协议、依赖、资源上限与权限理由；发布前检查源码、资源和清单，不打包运行数据或密钥。后续引入规范化内容摘要和可信来源签名，区分同名、同内容与同作者；更新核对变更、权限增量和数据迁移，保留可回退快照并模拟崩溃恢复。
4. **长期使用。** 增加启动和恢复、焦点/键盘、TalkBack、动态字号、深浅色、存储不足、断网、权限撤回和整包卸载测试。不应为入口读取聊天记录或在后台唤醒模型。验收冷启动到首帧、交互卡顿和后台唤醒次数，不拿合成图当真机指标。
5. **随后迁移 Apple。** [WidgetKit 与 App Intents](https://developer.apple.com/documentation/appintents/widgets-live-activities-and-controls) 需要独立扩展目标、平台允许的视图和签名，跨目标共享数据须配置权限并限制内容。[Control Center](https://developer.apple.com/documentation/widgetkit/creating-controls-to-perform-actions-across-the-system) 与 [App Shortcuts](https://developer.apple.com/documentation/appintents/app-shortcuts) 是不同入口；系统版本和设备可用性分别判断。控制中心控件为 iOS 18+，不能等同 Android 磁贴或承诺旧系统支持。可复用的是项目身份、动作描述、权限、预览快照与结果，而非任意脚本直接驻留系统进程。

## 可复现验证

```sh
cd app
flutter test test/scripting_studio_flow_test.dart test/mini_app_dsh_contract_test.dart test/mini_app_home_test.dart

# 模拟桌面票据的纯 Kotlin 合约测试（需 JDK 和 Kotlin 编译器）
work=$(mktemp -d)
kotlinc android/app/src/main/kotlin/dev/grassbag/grassbag/MiniAppHomeGate.kt \
  tool/android_shortcut_policy_test.kt -include-runtime -d "$work/home.jar"
java -jar "$work/home.jar"
```

验证覆盖真实 Flutter Shell 和 TSX 渲染、模拟 Android 传入载荷和系统快捷方式通道、真实工坊菜单、冷启动门控、恢复、取消、确认、交互、退出/重开、同名冲突、项目改变、临时聊天隔离、链接复制及普通导入不回归。没有在 Android 物理机上测系统 Intent 解析、启动器或系统服务，没有运行外部样本或连接在线模型。
