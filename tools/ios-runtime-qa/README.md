# iPhone / iPad 本机 DSH：独立运行时验收

这不是 GrassBag 安装包，也不改变 Runner、Android、macOS 或正式发布。先回答一个问题：**满足当前 DSH 要求的 Node 能否在 iOS 的无 JIT 环境启动，并连续完成两轮离线对话？**

- 上游 [Node.js 24.22.3](https://nodejs.org/dist/v24.22.3/SHASUMS256.txt) 源码加 [固定提交的移动配方](https://github.com/fogtape/nodejs-mobile/tree/d4aedf536d035bf4eeab7a7a6e18b73d154d0ea5)，不是把旧 NodeMobile 24.22.1 改名。应用 16 个运行时/构建补丁，不执行上游自动化脚本，不启用 JIT。官方版本头必须逐字不变；移动构建元数据跟随真实源码。校验解包后整树 SHA-256，不宣称 Xcode 二进制逐字可复现。
- [DSH 0.3.0-rc.2](https://registry.npmjs.org/@deepseek-ai/dsh/0.3.0-rc.2) 要求 Node ^24.22.3 或 >=26.13.1。复用仓库已有 npm 锁中的 25 个包，逐个校验 SHA-512、包名、版本和许可。仅放入 CLI 的版本清单、24 个实际使用的模块及许可，不运行 npm 生命周期脚本。**这是测试闭包，不是整个 DSH CLI。**
- 复用仓库现有 Cordis 测试上下文和本地连接守卫。真实 DSH AgentLoop，只有模型输出为合成数据，不读取用户账号、真实聊天、模型或工具。禁原生扩展及子进程，Node 仅获测试包和私有临时目录的文件权限。连接守卫是回归检查，不取代系统沙箱。回环 401/200 是运行时 HTTP 自测，不代表正式 gbridge 已接入。
- MIT/ISC 依赖保留许可，Node 构建树保留 Node、移动配方及 polywasm 声明；不包含 Linux 客体、iSH、OpenMinis 或第三方应用二进制。有意不做分发，正式嵌入仍需单独审查完整许可证与签名。

本目录自有代码、标记与清单遵循仓库根目录 [MIT 许可证](../../LICENSE)；上游依赖仍适用各自许可。

## Linux x64：先验证软件契约

从仓库根目录，Python 3.12+、Git、curl、tar。只用新临时目录，约需 1 GiB 可用空间。正常退出或中断都会回收该目录。首次从 nodejs.org、codeload.github.com、registry.npmjs.org 下载带固定摘要的输入。已有完整缓存可去掉两个 --fetch，任何摘要不匹配直接终止。

~~~bash
set -eu
qa="$PWD/tools/ios-runtime-qa"
python3 -B -m unittest discover -s "$qa" -p 'test_*.py'
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
python3 -B "$qa/prepare.py" mobile --cache "$work/cache" --out "$work/source" --fetch
python3 -B "$qa/prepare.py" fixture --cache "$work/cache" --out "$work/payload" --fetch
curl --proto '=https' -fsS --max-time 120 https://nodejs.org/dist/v24.22.3/node-v24.22.3-linux-x64.tar.xz -o "$work/node.tar.xz"
expected="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["linuxArchiveSha256"])' "$qa/fixture-lock.json")"
printf '%s  %s\n' "$expected" "$work/node.tar.xz" | sha256sum -c -
tar -xJf "$work/node.tar.xz" -C "$work" --strip-components=2 node-v24.22.3-linux-x64/bin/node
python3 -B "$qa/verify.py" --node "$work/node" --source "$work/source" --payload "$work/payload"
~~~

Linux 的 --jitless 会令 undici 缺失 WebAssembly。仅 Linux 测试通过 host-wasm.cjs 读取同一配方校验后的 polywasm；不改 Node 平台/版本，不把 Linux 结果标作 iOS。Apple 切片必须使用自身编入的 polywasm。验收要求私有文件读写、内存 SQLite、SHA-256、仅 127.0.0.1 的 HTTP 拒绝/成功、同一会话连续两轮中文输入、恰好 2 次模型调用/4 个文本增量/2 次 turn/end，最终 idle。

## Apple：只手动触发，不发布

[独立工作流](../../.github/workflows/ios-runtime-qa.yml) 仅允许本公开仓库 main 的 workflow_dispatch，使用 GitHub 托管的标准 macos-26 arm64。未加入普通推送检查，也不触发发版。默认只构建模拟器；可在同一次手动请求勾选 device_link，另起干净作业串行构建未签名的设备切片。两者不共享缓存或二进制。每个作业限 270 分钟，其中 Node 编译限 240 分钟。仓库转私有或机器不是 GitHub 托管时拒绝运行。

1. 先检查脚本、SDK 和 Objective-C 语法。模拟器作业在下载、编译 Node 前先运行 UIKit 启动预检：只读设备枚举超时才重试一次（45 秒、75 秒），分别新建 iPhone 和 iPad，核对启动标记并删除。任一步失败均不编译 Node；预检通过也不代表 DSH 可运行。设备链接作业不启动模拟器。
2. 创建源树前至少 12 GiB 实际可用，开编前至少 10.5 GiB，编译/链接低于 1.5 GiB 终止。删除自有编译目录后才启动 DSH 探针的模拟器，复用预检的系统和设备类型，但不复用设备；每次启动要求至少 4 GiB。不会删系统缓存或已有设备。
3. 校验 arm64 薄 Mach-O、LC_BUILD_VERSION 平台、最低系统、NodeMobile 版本字符串、_node_start 导出与探针的动态链接。**同为 arm64 也不能混用模拟器和设备。**
4. 模拟器作业为同一已安装系统分别新建 iPhone、iPad，启动独立测试进程，核对原生设备族、进程退出码、内存、耗时与上述完整 DSH 结果，然后仅删除本次创建的设备。没有可用组合或启动超时即失败，不重置服务。设备作业只编译和链接，不代表真机已验证。
5. 仅公开作业日志中的工具链、摘要、合成测试计数及必要诊断。禁用外部缓存，不上传包、报告、签名、标记或发布。没有 Apple 账号、付费运行器、真实服务凭据或用户电脑参与。

即使两个作业全部通过，仍需单独验证 **Runner 内启停、前后台授权吊销、正式 gbridge 对话、个人签名和真机行为**。不要将探针作为用户功能展示。
