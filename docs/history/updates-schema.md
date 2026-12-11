# 更新清单 schema

`updates.json` 是启动器检查更新用的清单文件，发布时托管在更新源上；
`resources/schemas/updates.schema.json` 定义其结构。

## 结构

```json
{
  "latest":     { "version": "…", "date": "…", "desc": "…" },
  "recommended": { "version": "…", "date": "…", "desc": "…" },
  "history": {
    "1.0.0": { "version": "1.0.0", "date": "…", "desc": "…" }
  }
}
```

- `latest`：最新发布（可含预发布）；`recommended`：推荐稳定版；
  两者与 `history` 的每个子块都是同一个 `release` 结构
  `{version, date, desc}`，`history` 的键即版本号。
- `version` 校验形如 `1.2.3`（允许 `-预发布` / `+构建` 后缀）；
  `date` 校验 `YYYY-MM-DD`；三个字段均必填。
- 模式为 draft-07；三个 Schema 的 `$id` 指向
  `https://raw.githubusercontent.com/NTS-Official/EzMinecraftLauncher/main/resources/schemas/<名字>.json`
  （无独立站点，编辑器从 raw.githubusercontent 解析）。

## 编辑器接入

- Zed：`settings.json` 的 `lsp.json-language-server.settings.json.schemas`
  把 `**/updates.json` 与 `**/resources/i18n/*.json` 关联到对应 raw 地址，
  并启用 `schemaDownload`。
- Taplo：仓库根 `taplo.toml` 的 `[[rule]]` 把 `launcher.toml` 与示例文件
  关联到 `launcher.schema.json`（toml-schema DSL 的 JSON 镜像）。

## 状态

当前没有发布版，仅定义结构；启动器尚未接入检查更新的代码。
