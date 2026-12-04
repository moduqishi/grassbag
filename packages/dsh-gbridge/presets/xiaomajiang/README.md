# 小码酱预设（内置）

随 `dsh-gbridge` 一起分发的内置智能体预设，来源为桌面端导出的
`xiaomajiang-preset.zip`（`preset-lcs.insert.yml` + `prompt-inject.md`）。

| 文件 | 说明 |
|---|---|
| `cordis.patch.yml` | 预设定义（22 项插件表 + persona prefix），即导出包的 `preset-lcs.insert.yml` 原文 |
| `prompt-inject.md` | 人设原文，仅作人读副本；真正生效的是 `cordis.patch.yml` 里的 persona `prefix` |
| `preset.definition.json` | 预编译的 live 注册定义（含 `!!js` 表达式哨兵），由 `scripts/build-bundled-preset-definition.mjs` 生成；用于在没有 `js-yaml` 的宿主上也能直接热注册 |
| `package.json` | 内置种子元数据（`grassbagPreset.bundled` / `bundledRev`） |

## 装载方式

`dsh-gbridge` 每次启动都会执行 `ensureBundledPresetsSeeded()`：

1. 扫描本目录下的每个预设包，计算 `cordis.patch.yml` 的 SHA-256；
2. 目标目录 `<dshHome>/grassbag-presets/<id>/` 不存在 → 直接物化并热注册；
3. 已存在且内容与内置副本一致 → 只补记种子状态（`adopt`）；
4. 已存在但仍是上一次种子写入的原文（未被用户改动）且 `bundledRev` 更高 → 覆盖升级；
5. 用户改过 / 自行导入过同名预设 → 保留用户版本，不覆盖；
6. 用户主动删除过的预设 → 记录墓碑，同一 `bundledRev` 内不再复活。

因此全新安装、从旧版本升级（旧版本没有该预设）、以及已经手工导入过同款预设的设备，
都能在更新后拿到可用状态，无需手工重新导入。

## 更新内置预设

改完 `cordis.patch.yml` 后：

```bash
node scripts/build-bundled-preset-definition.mjs xiaomajiang   # 重新生成 preset.definition.json
```

再同步递增 `package.json` 里的 `bundledRev`，重新打包 `gbridge.gbag` / `dsh-gbridge.tgz`，
老设备启动时即会自动升级。侧车文件带 `sourceSha256`，与 `cordis.patch.yml` 不一致时会被忽略并回退到
`js-yaml` 解析，避免注册了与磁盘内容不符的预设。
