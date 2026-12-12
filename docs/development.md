# GrassBag 开发指南

[返回首页](../README.md) · [连接电脑](pair-desktop.md) · [持续集成](../.github/workflows/ci.yml) · [多端发布](../.github/workflows/android-release.yml)

## 项目结构

| 目录 | 从这里开始 |
| :-- | :-- |
| [app](../app/) | Flutter 客户端。界面在 [lib/ui](../app/lib/ui/)，会话状态在 [app_state.dart](../app/lib/state/app_state.dart)。 |
| [app/apple](../app/apple/) | iOS、iPadOS 与 macOS 共用的 Swift 页面和输入宿主；并非所有页面都已迁移。 |
| [packages/dsh-gbridge](../packages/dsh-gbridge/) | 电脑和 Android 本机共用的 Cordis 桥接插件，提供 `/gbridge/v1`。 |
| [packages/gbridge-client-dart](../packages/gbridge-client-dart/) | Dart 客户端、流式消息处理和 DSH 直连适配。 |
| [packages/gbridge-protocol](../packages/gbridge-protocol/) | [协议说明](gbridge-v1-spec.md)和 JSON Schema。 |
| [runtime](../runtime/) | Android ARM64 运行环境打包、兼容层和手机操作工具。 |
| [scripts](../scripts/) | 版本号、插件打包和更新说明生成脚本。 |

手机既可以经连接助手访问电脑上的 DSH，也可以直接连接 `dsh web`。Android 本机模式由应用管理 Ubuntu 用户空间，使用私有 Unix socket 与连接助手通信。远程模式的终端、文件和权限以所连主机实际提供的能力为准。

渲染路径和回退开关见 [UI 适配与小程序](ui-adapter-and-miniapp-spec.md)。修改解释器或包导入前，请阅读 [Scripting 兼容性记录](scripting-studio-audit.md)。[早期架构设计](architecture.md) 描述了设计取舍，部分历史命名和计划与现有实现不同。

## 开发环境

- Flutter 版本以 [CI](../.github/workflows/ci.yml) 为准，当前为 **3.41.4**，使用同一套 SDK 中的 Dart。
- 连接助手要求 [Node.js ≥ 22.15.0](../packages/dsh-gbridge/package.json)，推荐与 CI 一致使用 Node.js 24。
- Android 构建需 JDK 17 和 Android SDK。Apple 构建需 macOS、相应平台的 Xcode SDK 和 CocoaPods。

下方命令均在仓库根目录执行。每行的括号会隔离目录切换，适用于 Bash 和 Zsh。

```bash
npm run test:release
(cd packages/dsh-gbridge && npm test)
node --test runtime/shims/*.test.mjs
(cd packages/gbridge-client-dart && dart pub get && dart analyze && dart test)
(cd app && flutter pub get && flutter analyze && flutter test)
```

仅开发 Flutter 界面时，可以先运行：

```bash
(cd app && flutter pub get && flutter devices)
# 将 DEVICE_ID 替换为上一条输出的设备 ID
(cd app && flutter run -d DEVICE_ID)
```

如果目标是 Android，请先按下一节准备运行资源。贡献测试请使用临时目录和演示账号，不要提交自己的连接凭据、签名文件或聊天记录。

## Android

[运行时打包脚本](../runtime/scripts/build-runtime-bundle.sh) 支持两种模式。以下命令二选一：

```bash
# 精简包：本机模式首次启用时下载并校验运行时，远程模式不需要此下载
bash runtime/scripts/build-runtime-bundle.sh --thin --github-repo moduqishi/grassbag

# 完整包：在构建时下载运行时并随 APK 分发
bash runtime/scripts/build-runtime-bundle.sh --full --fetch
```

```bash
(cd app && flutter pub get && flutter build apk --release --target-platform android-arm64)
```

[Gradle 配置](../app/android/app/build.gradle.kts) 只打包 `arm64-v8a`，最低 API 26。本地未提供发布密钥时默认使用调试签名，不能直接覆盖安装官方签名版本。正式发布流程要求配置以下 Actions Secrets，缺项会终止构建：

- `ANDROID_KEYSTORE_BASE64`：Base64 编码的签名文件。
- `ANDROID_STORE_PASSWORD`、`ANDROID_KEY_ALIAS`、`ANDROID_KEY_PASSWORD`：密钥库密码、别名和密钥密码。

需要手机操作时，在权限中心按任务授予必要权限。无线调试直接配对要求 Android 11 或更高版本；已有 Shizuku 环境的设备也可按应用内指引授权。普通聊天无需开启这些权限。

## Apple

```bash
(cd app && flutter pub get && flutter build macos --release)
(cd app && flutter pub get && flutter build ios --release --no-codesign)
```

第二条命令只验证无签名构建，不会安装到设备。需要真机调试时，打开对应 Runner 工作区，配置自己的签名团队和描述文件。原生页面、输入法和 Flutter 回退路径的复核方法见 [Apple 宿主说明](ui-adapter-and-miniapp-spec.md)。

## Web

```bash
(cd app && flutter pub get && flutter build web --release)
```

静态文件位于 `app/build/web/`。生产环境建议使用同一 HTTPS 域名：根路径提供静态资源，将 `/gbridge/v1/` 和 `/api/` 转发至对应的 DSH 服务，并支持 WebSocket 升级。不要让单页应用的兜底路由吞掉 API 请求。确需跨域时，按 [桥接端的来源策略](../packages/dsh-gbridge/lib/http-util.js) 配置 `GB_ALLOWED_ORIGINS`，仅列出受信任的来源。公共设备上不要保存登录凭据。

## 版本与更新

- 日常开发在 `main`，版本状态保存在独立的 `release-version` 分支。实际安装包版本来自发布流程，而非源码中占位的 `pubspec.yaml` 版本。
- 常规推送至 `main` 时，只有 `app/`、`packages/`、`runtime/`、`scripts/` 或多端发布工作流本身发生变化，才进入自动发布。仅修改 README 和 docs 不触发安装包发布。提交信息中的 `[skip release]` 可以跳过该次自动发布，不会关闭普通 CI。
- 发布流程也支持显式版本标签与手动执行。它检查版本和签名，构建 Android、Apple 安装包及连接助手，生成 `SHA256SUMS.txt`，并回写版本状态。以 [工作流](../.github/workflows/android-release.yml) 的当前条件为准。
- Android 可从「设置 → 关于与更新」检查版本。手动安装时请核对同一版本发布页里的校验值，连接助手也建议与应用一并更新。

```bash
# 与下载目录中对应文件在 SHA256SUMS.txt 的记录比较
shasum -a 256 grassbag-*.apk
```
