<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/hero-dark.webp">
  <img src="docs/assets/readme/hero-light.webp" width="100%" alt="GrassBag：Android 本机 DSH 容器、多端 App 和扫码连接电脑 DSH。左侧为本机引擎就绪页，右侧为远程项目对话。">
</picture>

<p align="center">
  <a href="https://github.com/moduqishi/grassbag/releases/latest"><strong>下载 App</strong></a> · <a href="docs/pair-desktop.md">连接电脑</a> · <a href="#试试专注周报">小程序</a> · <a href="docs/development.md">开发</a>
</p>

**GrassBag 是 DeepSeek Harness（DSH）的多端应用，支持在 Android、iPhone 和 iPad 上运行本机 DSH 引擎。** 不开电脑、不用越狱或 Root，也能在移动设备上处理项目。在 Android 上，还可以使用本机容器跑命令，并按需授权 AI 操控手机屏幕。

已有电脑上的项目？用手机扫码连接电脑 DSH，继续原来的对话。你也可以在 iPad 或 Mac 上并排查看会话和工作区，或自行部署 Web 端。

<p align="center">
  <a href="docs/assets/readme/01-chat.webp"><img src="docs/assets/readme/01-chat.webp" width="32%" alt="项目对话：提出计时需求，查看文件操作记录和专注、休息时长表"></a>
  <a href="docs/assets/readme/02-diff.webp"><img src="docs/assets/readme/02-diff.webp" width="32%" alt="深色模式下查看 timer.ts 的逐行增删，可复制 Diff 或引用改动继续问"></a>
  <a href="docs/assets/readme/03-miniapp.webp"><img src="docs/assets/readme/03-miniapp.webp" width="32%" alt="运行专注周报小程序：七天柱状图、目标完成率和今日轮数调节器"></a>
</p>

<p align="center"><sub>同一个计时器项目，从对话到代码，再到周报。点图放大。</sub></p>

## 下载安装

从 [GitHub Releases](https://github.com/moduqishi/grassbag/releases/latest) 下载对应安装包。**Android 与 iOS / iPadOS 版都支持本机运行 DSH**，也可直接连接已有的电脑 DSH 服务。

| 设备 | 运行位置 | 安装方式 |
| :-- | :-- | :-- |
| **Android** | **容器**或电脑 | ARM64 APK |
| **iPhone / iPad** | **本机引擎**或电脑 | IPA 需自签 |
| Mac | 本机或远程 | Apple 芯片 ZIP |
| 浏览器 | 已有服务 | [自行部署 Web](docs/development.md#web) |

APK 最低安装版本为 Android 8.0。iPhone 和 iPad 共用未签名的 IPA，需自行签名后安装。远程连接支持 iOS / iPadOS 15+，本机 DSH 引擎需要 iOS / iPadOS 17+。官方 IPA 默认使用轻量 NodeMobile 模式，不内置 iSH / Alpine；自行构建时可选择加入 iSH，详见 [第三方许可说明](runtime/THIRD_PARTY_ISH_NOTICE.md)。Mac 版要求 macOS 12 及以上。发布页还提供电脑端插件 `dsh-gbridge.tgz` 和校验文件 `SHA256SUMS.txt`。

## 第一次连接

**只带了手机或平板（Android / iPhone / iPad）**

选择「本机独立运行」后，Android 会按提示部署 Ubuntu 容器与 DSH；iPhone 和 iPad 首次启用本机模式时，按需从 [公开 iOS r2 运行时](https://github.com/moduqishi/grassbag/releases/tag/ios-runtime-arm64-r2) 下载 DSH 引擎包，不下载 Alpine。引擎启动后再配置模型。需要完整终端可连接远程主机；只连接电脑时无需下载本机运行时。**本机运行的是工具和工作区**，使用云端模型仍需联网，费用和数据处理规则由模型服务商决定。

**电脑上已有项目**

- **DSH Desktop**：复制 [GrassBag 连接助手](https://github.com/moduqishi/grassbag/releases/latest/download/dsh-gbridge.tgz) 的链接，在「插件 → 添加插件」里粘贴并安装。打开「手机连接」，用 GrassBag 扫描二维码，选中原来的工作区。
- **已在用 `dsh web`**：可以不装插件。把终端打印的完整地址粘贴到「连接电脑」。如果地址是 `localhost` 或 `127.0.0.1`，手机无法直接访问，按 [macOS、Windows、Linux 配对指南](docs/pair-desktop.md) 改用可信局域网地址。

直连适合对话和切换会话。需要远程终端、文件改动或小程序工具时，请安装与客户端配套的连接助手。连接链接和二维码可能含有凭据，请勿公开。

[![手机打开连接电脑面板，宽屏端显示同一示例项目中的会话列表与回复。](docs/assets/readme/pairing.webp)](docs/assets/readme/pairing.webp)

> 临时聊天不会进普通会话列表。退出时客户端会清理草稿并请求删除受管临时文件；异常中断后的清理可能延迟。这不代表模型服务商、外部工具或系统日志没有留存。详见 [临时聊天与热重载](packages/dsh-gbridge/README.md#临时聊天与热重载)。

## 试试专注周报

第三张图里的 [专注周报](docs/examples/focus-week.tsx) 只有一个 TSX 文件。不用配置模型，也不用授权它访问网络或项目文件。

1. 打开 [示例源码](docs/examples/focus-week.tsx)，复制完整内容。
2. 在「功能 → 小程序与应用工坊」点「从剪贴板导入」。在检查页选择「保存副本，不运行」，再点「专注周报」打开。旧版本可能直接运行，导入前请先审阅源码。
3. 在「今天完成」旁点一次 **＋**，本周专注时长会从 **650** 变为 **675 分钟**，完成率从 **87%** 变为 **90%**。示例数据会在重新打开时重置。

也可以从「用 AI 构建小程序」开始，描述你想做的工具。工坊支持导入 `.scripting`、`.zip` 和源码文件；能解包不等于能运行所有系统 API。参见 [兼容范围与限制](docs/scripting-studio-audit.md)。

## 参与开发

[本地构建与测试](docs/development.md) · [桥接协议](docs/gbridge-v1-spec.md) · [渲染与小程序](docs/ui-adapter-and-miniapp-spec.md) · [提交问题](https://github.com/moduqishi/grassbag/issues)

反馈时请附上客户端版本、系统版本和连接方式。截图或日志中请遮住密钥、配对链接和私人项目内容。

<sub>[MIT 许可](LICENSE) · 本页界面由 GrassBag 在 Flutter 测试环境中渲染，使用示例项目与演示数据。</sub>
