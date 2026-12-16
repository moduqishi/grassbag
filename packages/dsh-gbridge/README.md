# dsh-gbridge

零侵入的 DeepSeek Harness (DSH) Cordis 桥插件，为 **GrassBag** 原生 Android 客户端提供稳定、抗上游演进的 `/gbridge/v1` 协议面。

## 特性

- **零依赖、零补丁**：纯 Node.js 22+ 标准库实现（含内置 RFC 6455 WebSocket 服务端），无需修改 `@deepseek-ai/dsh` 源码。
- **双监听安全隔离**：
  - 远程主机：直接挂载于 DSH `webServer`（`/gbridge/v1/*` 与 `/gbridge/v1/stream`），使用宿主认证，不自行判断登录期限。
  - Android 本机：配置 `GBRIDGE_UNIX_SOCKET` 与 `GBRIDGE_TOKEN` 后额外启动 `0600` 权限私有 Unix Domain Socket，通过内核 UID 隔离手机上其他应用。
- **单连接多路复用与断线续传**：`/gbridge/v1/stream` 支持全局递增 `seq`、2000 帧环形缓冲 `resumeFromSeq` 补帧、35ms 流式聚合与引用计数上游流管理。
- **12 大隔离域适配器 + SDUI v1 + 逃生舱换票**：通过 `ctx.typertGateway` 进程内零网络调用全部官方能力，按 `GET /gbridge/v1/capabilities` 动态发现。
- **内置智能体预设种子**：`presets/` 下随插件分发的预设（当前为「小码酱」`lcs`）会在每次启动时幂等灌装到 `<dshHome>/grassbag-presets/` 并热注册；内容哈希 + `bundledRev` 让全新安装、旧版本升级、已手工导入同名预设、用户改过的副本、主动删除的设备各自得到正确结果，见 `presets/xiaomajiang/README.md`。
- **`models.dev` 模型参数自动补全**：内置按需加载、12 小时内存缓存 + 14 天磁盘离线回退 + 主流旗舰模型内置兜底的参数索引引擎；同时打通 `llm.discoverModels` / `POST /gbridge/v1/providers/discover` 自动参数补全、`/api/gbridge/models-dev` 与 `/gbridge/v1/models/autocomplete` 接口，以及 DSH 官方模型设置页插槽（`settings.models.provider-card` 与 `settings.models.footer`），支持输入模型 ID 失焦自动补全、检索 `models.dev` 添加模型与一键批量补全显示名称、上下文窗口、最大输出 Token、视觉多模态与推理挡位。

## 临时聊天与热重载

- Cordis 插件重载会改变 `bootId`，但不一定更换 DSH 进程。创建时返回的随机 `ephemeralLease` 只在本次会话内使用。客户端在重连后向 `GET /gbridge/v1/sessions/:id/ephemeral` 核对会话、隔离目录和原租约，不能仅凭会话 ID 恢复，也不会转发给普通会话。
- 若 POST 回包丢失，客户端只读核对 `requestId`。桥在内存中保留最近 64 个投递状态，不保存消息原文或附件；只有 DSH 明确确认的回执才算已接收。状态不明时保留内存草稿，交由用户确认，不自动重复发送。
- 正常退出临时模式或 App 时发起清理；异常断开时，最后一个订阅断开后默认保留 60 秒重连窗口，正在生成也不会无限续期。服务进程也被强杀时，下次启动按目录归属和崩溃标记清理。未完成交接的插件也受这一期限限制。
- 这不是“全程不写任何文件”：DSH 运行中可能产生临时工作目录、会话记录和附件。恢复标记不含提示词、租约或回执。清理仅覆盖本应用及受管桥，不含第三方模型服务、系统日志、用户主动导出的文件或外部工具的写入。

### 临时会话独立选模

`chat.ephemeralSessionModel` 由连接器依据运行能力宣告，不根据版本号开启。选项在创建临时会话后、首条输入之前，或下次手动发送且队列空闲时确认。仅对原租约的在线会话使用 `agent.model.select` 并读回；不调用会同步主机默认值的 `session/selectModel`。下表版本是已验证的样本，不是白名单：

| 官方运行时样本 | 目录校验（随后仍需 resolveCallConfig） | 离线内存会话结果 |
| --- | --- | --- |
| 0.3.0-rc.2 | `isModelInCatalog(provider, model)` | 双次切换，普通会话不变 |
| 0.2.2-rc.5 | `listProviders()` 确认唯一提供者，再以 `listModels(provider)` 核对提供者与唯一模型 ID | 双次切换，普通会话不变 |
| 缺少两种目录契约、会话状态或在线写入能力 | 不猜测，不更改默认值 | 缺目录契约时不宣告；运行时无法确认则拒绝执行 |

上述验证使用真实 Agent 和离线模拟模型，不代表真机或外部模型服务已通过。直接目录校验返回否或抛错时不会尝试旧契约。

## 待办格式反馈

- DSH 核心拥有 `todo_write`。仅在当前工具的公开 schema 符合时提示数组写法；收到原生 `INVALID_ARGS` 且缺失 `todos` 或类型非数组时，在原错误后给出完整数组例子。模型需以新调用纠正，桥接不重放、不包裹字符串、不清空清单，不改变审批或覆盖其他策略的结果。
- 在隔离项目装好官方 DSH 后，运行 `GRASSBAG_DSH_TEST_ROOT=/path/to/isolated-project node --test test/todo-guidance.test.mjs`。测试调用真正的 `ctx.tools.execute`，只向内存会话记录合成待办；没有该变量时仍检验契约与策略，但跳过真实核心。该项验证不等于宿主连接或在线模型测试。

## Web 身份与核心兼容性

DSH 0.2 的 Web 路由由桥调用 `connection.admit(req)`；提供认证回调的宿主则由 WebServer 先校验，桥只接收它传入的有效 owner PeerScope。缺失、非拥有者或失效的身份不能降级为本机调用。授权失效会断开对应 WebSocket，其他客户端不受影响。配对端口和 Android 本机 Unix socket 仍各自验证凭据，不接受 Web 请求携带的身份字段。

可在 GitHub Actions 手动运行 **DSH Compatibility (manual)**，分别检查
[DSH 0.2.2-rc.5](https://github.com/deepseek-ai/deepseek-harness/releases/tag/dsh-v0.2.2-rc.5)
和 [DSH 0.3.0-rc.1](https://github.com/deepseek-ai/deepseek-harness/releases/tag/dsh-v0.3.0-rc.1)。
它不是推送、PR 或发版关卡，不会修改 Android 内置核心。使用
[`runtime-lock.json`](../../runtime/runtime-lock.json) 里的 Node 24.22.3；
0.3.0-rc.1 要求 `^24.22.3 || >=26.13.1`，并非任意 Node 26 都可用。

在仓库根目录也可显式运行：

```bash
(cd app && flutter pub get)
node scripts/dsh-compatibility.mjs check 0.2.2-rc.5
node scripts/dsh-compatibility.mjs check 0.3.0-rc.1
```

`check` 只从 npm 官方 registry 取得精确的 `@deepseek-ai/dsh` 发行包，
核对脚本中审核过的 SHA-512，并用隔离 lockfile 验证 npm 依赖包。它使用临时
HOME、空 npm 配置，不用凭据、不执行安装脚本，不读真实 DSH 用户数据。
传递依赖在准备时解析并校验，并非跨时间固定同一套版本。执行测试时，Node/Dart
测试连接被限制为回环及本次私有 Unix socket；手动 CI 还把子进程放进只有
回环的网络命名空间。若希望先安装再断网，先对**不存在**的临时目录
运行 `prepare VERSION /absolute/fixture`，再对相同目录运行
`run VERSION /absolute/fixture`；用完可删除该专用目录。

- **实际核心和桥**：运行真实 `dsh web`；检查未认证 HTTP/WS 被拒绝、登录后
  普通首轮和续聊能调用 `miniapp_list`。Android slim/full 两组通过真 0600
  Unix socket 并验证缺凭据返回 401；另查真实队列、工具与待办。
- **小程序 App**：真实 DSH 工具执行管道，合成模型和回环传输；验证校验、权限、
  正常全屏打开已安装小程序、持久化与第二轮修改。没有在线账号、模型输出质量、
  实体 Android 上的容器安装或其他 DSH API 的兼容结论。

运行器会核对真实测试名称和结果；任一必需测试缺失、跳过或失败都不会报通过。
旧的 `0.2.2-rc.4` 或单项调试仍可以指向单独安装的夹具，通过
`GRASSBAG_DSH_TEST_ROOT=/absolute/isolated-project` 运行
`node --test runtime/shims/miniapp-profile.test.mjs` 等定向测试；必要时再设
`GRASSBAG_DSH_TEST_UDS=1`。这是旧的手工入口，不是上述两版本矩阵的一部分；
不设置夹具时，普通默认 CI 依旧会跳过依赖真实核心的用例。
