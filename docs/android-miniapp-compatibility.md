# Android 小程序入口与 Scripting 兼容边界

**先选入口。** 要从桌面继续使用本机小程序和已保存的数据，选择「添加到桌面」。想直接看到已公开的完成进度，选择「桌面进度卡」。要带参数临时体验，不动原来的记录，选择「复制试用链接」。这些方式都不会自动安装或在后台执行脚本。

## 从项目添加 Android 桌面进度卡

这是 **Android 9+、支持固定小组件的系统桌面** 上的一种 [AppWidget](https://developer.android.com/develop/ui/views/appwidgets)，不是快捷图标或常驻的 Flutter 视图。它显示项目名称、最近一次同步的整数进度和进度条；点整张卡打开当前版本的离线小程序。适合专注轮数、阅读目标等，不应用于验证码、账号、敏感状态或要求实时准确的数据。

1. 在普通会话中让 AI 创建一个只用本机 Storage 的离线 TSX 项目，或者在工坊保存下面的 `index.tsx`。项目名例如「专注练习」，限 1–24 个中英文等字母、数字、内部空格、下划线、间隔号、括号或短横线。和桌面快捷方式一样，内置、导入副本、未保存及有其他能力的项目不开放。
2. **从工坊正常运行已保存的项目**，点一次「完成一轮」。预览或 AI 自检不算。退出小程序，在项目的「更多操作」选择「桌面进度卡」，核对「专注练习 1 / 4」，确认允许桌面看见名称和后续进度，再在系统桌面添加。[发出请求](https://developer.android.com/reference/android/appwidget/AppWidgetManager#requestPinAppWidget(android.content.ComponentName,%20android.os.Bundle,%20android.app.PendingIntent))不代表用户确认或桌面放置成功。
3. 点卡片打开同一份本机数据，完成下一轮，回到桌面应看到 2 / 4。多张卡按项目版本分别更新。进度卡不定时刷新，不执行脚本、不读取聊天和主机；保存失败或强制结束进程可能保留上一次数值。内容会交给系统桌面显示，请不要发布私密信息。
4. 工坊同一菜单可以「再添加一张」或「停止桌面显示」；后者清空这个项目的所有卡片，不影响项目和本机记录。在桌面移除单张卡不删除数据。修改/删除项目或撤销存储授权后，旧卡不能打开新版；残留的空卡可手动移除。跨设备恢复没有本机绑定时，必须重新添加。

```tsx
import { Storage, Text, Button, VStack, useState } from "scripting"

export default function Focus() {
  const [n, setN] = useState(Storage.get("count") ?? 0)
  function save(value) {
    Storage.set("count", value)
    Storage.set("grassbag.widget", { value: value, goal: 4 })
    setN(value)
  }
  return <VStack spacing={16}>
    <Text font="title">专注练习</Text>
    <Text font="largeTitle">{n + " / 4"}</Text>
    <Button title="完成一轮" action={() => save(n < 4 ? n + 1 : 4)} />
    <Button title="重新开始" action={() => save(0)} />
  </VStack>
}
```

**给作者的约定。** 在已保存项目的主界面显式写 `Storage.set("grassbag.widget", {value: n, goal: 4})`。这是独立公开字段，不读取任意键或共享存储。对象只能是两个整数，`0 ≤ value ≤ goal ≤ 999` 且 `goal ≥ 1`。不要在项目源文件、标题或此字段中包含密钥和隐私内容。首次添加读取已确认保存的该字段；后续仅由已安装的前台项目在本机写入成功后推送。移除字段或提交无效值会停用卡片。只有点击确认时才会申请固定。卡片自身不运行任意 [Scripting widget.tsx](https://scriptingapp.github.io/guide/Widget/Widget%20Quick%20Start)；`Widget.present` 仍是工坊内预览，不能把 iOS 的时间线、意图、交互控件或远程刷新等同于此能力。

**系统侧边界。** 独立的非导出接收器仅渲染受限 RemoteViews。待确认请求最长五分钟，私有文件只记不透明票据、时间与摘要，不保存待确认标题、数字或源码。系统确认回执必须提供属于本组件的新 ID、一次性随机值和匹配摘要；应用只保存已同意的显示内容与版本票据，不参与系统备份。点按使用不可变的私有入口，再经过快捷方式同样的前台权限、唯一安装版本、临时聊天及导航校验。桌面和系统可能保留历史预览缓存，应用不能控制其清理时机。

**本轮验证。** 在独立的 Android API 36 Pixel 6 模拟器中，使用 Pixel Launcher 和两个自写的离线项目，验证系统取消与确认、3×1 显示、冷/热打开、多项目和同项目多张卡、停止显示后旧点击无效、拖动移除，以及卸载重装不恢复旧卡。跨设备备份还原没有实测；ID 映射只做了 Kotlin 状态机测试。未测试实体手机、其他厂商桌面或在线模型。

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

## 已装过同名小程序，再导入会怎样？

[Scripting 的试用链接](https://scriptingapp.github.io/zh/guide/Script/Script)通过名称定位项目。之前再导入同名包会保存两份相同名称的项目，哪怕 ID 不同，原来的链接也无法唯一匹配。现在先比较、再另存：

1. 从工坊选择本地文件、剪贴板或受支持的链接。链接仍要先确认下载。检查页显示导入版本，若本机有唯一同名项目，还会并列显示其版本、静态识别的新增权限和入口差异。版本号是项目声明或默认值，不是作者认证，也不判断新旧。
2. 点 **查看文件差异**，可比较两个 Scripting 项目中新增、缺少或内容不同的文件。按需进入只读的源码对比；二进制资源只列文件名和状态。检查结果多于 16 条可打开完整列表。比较不取用运行记录、账号、权限授权值或聊天数据。
3. 例如已安装「每日专注」，新包将另存为「每日专注（导入）」，如仍有重名则追加序号。合集按整批预留名称，勾选子集也不会在保存时改名。确认只保存选中的副本，使用新 ID，不运行、不覆盖、不继承原项目数据或授权。新包的 AI 技能默认关闭，导入副本仍不能直接添加为可信桌面入口。
4. 原试用链接仍匹配原项目；为副本分享链接请用副本菜单重新复制。旧版已经存在的多份同名项目不会被自动修改，也不会自动选一个作为比较对象。请在工坊逐一核对并修改重名。单纯打开或保存 TSX 不会用原始 `script.json` 抹掉本地别名；主动更改清单中的名称仍会生效。
5. 导入核对时项目发生变化，需要重新检查；切换对话或进入临时聊天会中止未提交的检查。临时聊天不接收文件导入或试用链接。此流程不是原地升级，不验证发布者身份，也不会替其他项目授予权限。

## 项目更新、回滚与本机数据

| 操作 | 本机数据与权限 |
|---|---|
| 工坊保存修改，或同一项目经 AI 保存 | 更新现有项目 ID 的源文件或 JSON 布局，不复制、清空或自动迁移已保存的运行数据。新版本仍需自行兼容原来的字段。普通运行读取当前设备上的项目数据，临时运行不读取或写入这份数据。 |
| 更多操作 → 还原上个版本 | 恢复最近一次不同的项目内容（包括 JSON 页面与默认值）。不恢复用户运行数据或已撤销的授权。只在当前应用进程内可用，最多记住最近五个项目，合计约 8 Mi UTF-16 code units。 |
| 从文件重新导入 .scripting、或创建副本 | 这是新的项目 ID，不覆盖同名项目，也不携带运行数据或权限授权。需要原数据时，重新打开现有项目。 |
| Android App 覆盖升级 / 卸载再装 | [Android 覆盖升级](https://developer.android.com/google/play/app-updates)须符合应用 ID、签名和版本要求。卸载会清除本机应用数据；GrassBag 不参与 Android 云备份。导出的项目包不是运行数据备份，重装后不承诺恢复数据或回滚历史。 |

[Scripting 的 Storage 文档](https://scriptingapp.github.io/guide/Utilities/Storage)区分脚本私有与显式共享存储。上表描述的是 GrassBag 的项目 ID、导入与回滚；不代表能从 Scripting 或另一台设备迁移已运行的数据。

## 为什么没有第三块「打开小程序」磁贴？

Android 已注册「随手问」和「引擎 / 急停」两个系统入口，不会在添加项目时改写它们。[Android 快捷设置指南](https://developer.android.com/develop/ui/views/quicksettings-tiles?hl=en)建议每个应用最多两块磁贴，并建议用快捷方式而非磁贴单纯启动应用。这是设计建议，不是 Android 的数量硬限制。直接打开一个项目请使用桌面快捷方式；查看进度请使用桌面进度卡。

后续适合磁贴的是频繁、明确且可撤销的单一操作，而非任意脚本入口。需要用户主动选择并由系统确认添加，敏感操作在系统解锁后重新核验本机项目、权限和版本，锁屏不展示私密数据。现阶段不提供脚本磁贴，也不把 Android 入口称为 iOS ControlWidget 兼容。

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
2. **小组件与操作。** [Android AppWidget](https://developer.android.com/develop/ui/views/appwidgets) 已支持本机进度快照，不在桌面上启动完整 Flutter 和 DSH；后续研究新的公开数据类型、刷新时间和离线态。现有两个 [快捷设置磁贴](https://developer.android.com/develop/ui/views/quicksettings-tiles) 是应用级入口，不是任意脚本磁贴。后续用受管槽位绑定已审查动作，需解锁、可撤销、点击幂等；不为每个项目动态注册服务或高频轮询。
3. **创作与分发。** 手写或聊天生成 → 自测与错误定位 → 真机试用 → 比较并确认。包内应明确入口、最低宿主协议、依赖、资源上限与权限理由；发布前检查源码、资源和清单，不打包运行数据或密钥。后续引入规范化内容摘要和可信来源签名，区分同名、同内容与同作者；更新核对变更、权限增量和数据迁移，保留可回退快照并模拟崩溃恢复。
4. **长期使用。** 增加启动和恢复、焦点/键盘、TalkBack、动态字号、深浅色、存储不足、断网、权限撤回和整包卸载测试。不应为入口读取聊天记录或在后台唤醒模型。验收冷启动到首帧、交互卡顿和后台唤醒次数，不拿合成图当真机指标。
5. **随后迁移 Apple。** [WidgetKit 与 App Intents](https://developer.apple.com/documentation/appintents/widgets-live-activities-and-controls) 需要独立扩展目标、平台允许的视图和签名，跨目标共享数据须配置权限并限制内容。[Control Center](https://developer.apple.com/documentation/widgetkit/creating-controls-to-perform-actions-across-the-system) 与 [App Shortcuts](https://developer.apple.com/documentation/appintents/app-shortcuts) 是不同入口；系统版本和设备可用性分别判断。控制中心控件为 iOS 18+，不能等同 Android 磁贴或承诺旧系统支持。可复用的是项目身份、动作描述、权限、预览快照与结果，而非任意脚本直接驻留系统进程。

## 可复现验证

```sh
cd app
flutter test test/mini_app_import_comparison_test.dart test/mini_app_progress_card_test.dart test/scripting_studio_flow_test.dart test/mini_app_dsh_contract_test.dart test/mini_app_home_test.dart

# 模拟桌面票据的纯 Kotlin 合约测试（需 JDK 和 Kotlin 编译器）
work=$(mktemp -d)
kotlinc android/app/src/main/kotlin/dev/grassbag/grassbag/MiniAppHomeGate.kt \
  tool/android_shortcut_policy_test.kt -include-runtime -d "$work/home.jar"
java -jar "$work/home.jar"
kotlinc android/app/src/main/kotlin/dev/grassbag/grassbag/{MiniAppHomeGate,WidgetLedger}.kt \
  tool/android_widget_policy_test.kt -include-runtime -d "$work/widget.jar"
java -jar "$work/widget.jar"
```

验证覆盖真实 Flutter Shell 和 TSX 渲染、模拟 Android 传入载荷和系统快捷方式通道、真实工坊菜单、冷启动门控、恢复、取消、确认、交互、退出/重开、同名冲突、项目改变、临时聊天隔离、链接复制及普通导入不回归。没有在 Android 物理机上测系统 Intent 解析、启动器或系统服务，没有运行外部样本或连接在线模型。
