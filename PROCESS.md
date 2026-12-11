# PROCESS

进度记录：每轮更改完成后在此追加一节（日期、内容、验证）。
历史完成的实施进度归档在 `docs\history\`（按功能/修复分块）。

## 2026-12-11 本地化 JSON 统一管理

目标：把 `src/ui/winui3/l10n.zig` 内写死的双语字符串改为从
`resources/i18n/zh_cn.json` 与 `resources/i18n/en_us.json` 读取，JSON 作为
文案唯一来源；并按用户要求补 `resources/schemas/i18n.schema.json` 供校验与
编辑器集成。

- `resources/i18n/zh_cn.json`、`en_us.json`：全部 168 个键（简单文案 +
  带参数模板），占位符 `{0}`…`{9}`，字面花括号 `{{`/`}}`；两语言词序差异
  由模板占位符编号表达（如 `java_behind` 英译交换版本与需求顺序）。
- `resources/schemas/i18n.schema.json`：draft 2020-12，全键清单 +
  `additionalProperties: false`（未知键拒绝、缺键允许回退），供编辑器
  补全与校验。
- `src/ui/winui3/l10n.zig` 重写：`Key` 枚举不变并新增 51 个模板键；
  `Table` 双语言矩阵；`fillTable`/`loadTable` 用 `jsonz` 解析进调用方 arena；
  `boot(arena)` 从 exe 同目录 `resources/i18n/` 读取（构建安装步骤会复制），
  失败退回内嵌副本，再失败退回 `@tagName(key)`；`install(?*const Table)`
  可整体替换；`substitute` 运行时填模板（越界占位符原样保留，溢出截断）；
  全部格式化自由函数签名不变，改为预格式化数字 + `render`。
- 内嵌副本：`@embedFile` 不能跨模块根目录，`build.zig` 用 WriteFiles 步骤把
  两份 JSON 复制进生成目录并生成 `embedded.zig` 引用；JSON 更改会随构建
  自动重新嵌入。
- `build.zig`：winui 模块导入 `jsonz` 与生成的 `i18n_embed` 模块；
  安装步骤新增 `resources/i18n/` → `zig-out/resources/i18n/`。
- `src/main.zig`：`mcl.io.install` 之后立即 `l10n.boot(arena)`。
- `docs/ui/l10n.md` 重写为 JSON 用法；`docs/history/localization.md` 等四个
  历史文件归档此前的完成轮次；`PROCESS.md` 精简为仅当前轮。
- 测试：键/表对齐（内嵌 JSON 覆盖全部枚举键）、两语言非空且不同、
  占位符定位/转义/越界/截断、`javaBehind` 英文词序、`install` 覆盖与
  缺键回退；原有 UI 测试全部保留通过。
- 验证：`zig fmt --check`、`zig build test`（通过）、`zig build`（退出 0）；
  `zig-out\bin\EzMinecraftLauncher.exe --help` 实测从磁盘 JSON 输出中文用法。
- 遗留：`zh_cn_gpt.json` 为空占位文件（用户草稿），未纳入 schema 也不参与
  加载；schema 中占位符格式仅作 description 约定，不做 pattern 强校验。

## 2026-12-11 配置迁移到 launcher.toml

目标：把 `src/core/storage/config.zig` 的扁平 `config.json` 换成
`launcher.toml` 文档体系，结构对齐 `resources/schemas/launcher.schema.toml`。

- `build.zig.zon` 新增依赖 `toml`（sam701/zig-toml，zig-0.17 分支，
  commit 4a13e49）；`build.zig` 给 emcl 模块加导入。
- `config.zig` 重写为四个模式组 + 一个扩展组：
  `[properties]`（language、schema_version）、`[settings]`（theme、render_mode、
  dpi_awareness、auto_update、auto_checkupdate、concurrent_threads、
  use_discrete_settings）、`[auth]`（mode、dont_bother_me_pls、
  offline_usernames、selected_offline_username）、`[jvm]`（auto、use_discrete、
  mem、paths、selected、custom_args）、`[launcher]`（game_root、
  selected_instance、check_assets、log_level，模式未覆盖的启动器自有字段）。
  新增枚举 `Language`（补 zh_tw/zh_cn_gpt）、`AuthMode`、`RenderMode`。
- `load`：文件缺失先一次性迁移同目录旧 `config.json`（损坏同样回退默认值）；
  未知键忽略；读入后 `sanitize` 钳制（mem 512–65535、concurrent_threads
  0–63、schema_version 0 修复为 1）。`save` 仍为 tmp + 原子替换；写出由
  模块直出（toml 库序列化器对字符串列表只写首个元素，弃用）。
- 调用点改名：`shell.zig` 全部改为 `cfg.auth.*`/`cfg.settings.*`/
  `cfg.jvm.*`/`cfg.properties.*`/`cfg.launcher.*`；`main.zig` 诊断包与
  `logging.zig` 诊断测试改用 `launcher.toml`。
- 文档：`docs/core/storage.md`、`docs/overview.md`、`docs/core/java.md` 更新；
  `docs/history/config-toml.md` 归档本节。
- 验证：`zig build test`（176 通过）、`zig build`（退出 0）、
  `zig fmt --check` 通过。

## 2026-12-11 launcher.schema.toml 的 JSON 版本

目标：为 tombi/taplo 语言服务器生成 `launcher.schema.toml` 的 JSON Schema
版本（两者只认 JSON Schema）。

- 新增 `resources/schemas/launcher.schema.json`（draft-07，taplo 明确支持
  的版本）：`$defs` 保留 toml-schema 的可复用类型（u4、u16、f16_norm、
  四个组），根属性 `$ref` 到各组；DSL 的 `allowedvalues`→`enum`、
  `min/max`→`minimum/maximum`、`itemtype`→`items`、`uniqueitems`→
  `uniqueItems`；注释转 description。根对象保持开放（未关
  additionalProperties），便于 `[launcher]` 扩展组与未来字段。
- `setting.dpi_awareness` 的表名笔误在 JSON 版里归位到 `settings` 组。
- 发现与实现的差异（schema 本轮有改动，暂未改代码）：
  settings 组新增 `log`、`log_level`（DEBUG/INFO/WARN/ERROR 大写）、
  `downloading_concurrent_threads`（u4）；`jvm.use_discrete_settings`；
  而 `config.zig` 目前写 `settings.concurrent_threads`、`jvm.use_discrete`、
  `[launcher] log_level`（小写枚举）。需要下一轮对齐时再动代码。

## 2026-12-11 配置按 schema 对齐

目标：把 `config.zig` 对齐到当前 `launcher.schema.toml`；并明确
`dont_bother_me_pls` 的语义（禁用 Prism 式启动前正版账号检查，该检查尚未
实现，先保留开关）与 `settings.log`/`log_level` 的作用域（启动器自身日志，
与游戏日志无关）。

- `Settings` 新增 `log`（默认 true）、`log_level`（`LogLevel`，默认 INFO）；
  `LogLevel` 枚举标签改为模式中的大写 `DEBUG/INFO/WARN/ERROR`，toml 字符串
  直接映射；`log_level` 从 `[launcher]` 移入 `[settings]`。
- `Jvm.use_discrete` 更名 `use_discrete_settings`；`Launcher` 不再存
  `log_level`。旧 `config.json` 迁移用 `LegacyLogLevel`（小写）+ 映射函数
  转大写；旧数值超宽（schema_version u4、mem u16）用 `std.math.cast`
  兜底。
- 行为接线：`shell.zig` 启动时把 `settings.log_level` 写入
  `Logger.setMinLevel`；`settings.log` 关闭时 `Logger.disabled = true`，
  日志文件停写、UI 日志页实时监听不受影响。`jvm.mem` 改为 u16 后 UI 写入
  点用 `std.math.cast`/`@intCast(clamp)` 适配。
- `launcher.schema.json` 的 `dont_bother_me_pls`、`log`、`log_level`
  description 按上述语义更新。
- 文档：`docs/core/storage.md` 字段表同步；`docs/history/config-toml.md`
  追加对齐节。
- 验证：`zig build test`（176 通过）、`zig build`（退出 0）、
  `zig fmt --check` 通过。

## 2026-12-11 移除旧配置迁移

用户确认：启动器没有发行版，近期也没有发布打算，无需 config.json →
launcher.toml 迁移路径。

- `config.zig` 删除 `loadLegacyOrDefaults`/`loadLegacyJson`/`LegacyConfig`/
  `LegacyLogLevel`/`modernLogLevel` 与 `jsonz` 导入；`load` 缺文件或空文件
  直接返回默认值。
- 删除两个迁移测试；文档（storage.md、overview.md）同步去掉迁移说明。
- 验证：`zig build test`、`zig build`、`zig fmt --check` 通过。

## 2026-12-11 更新清单 schema

- `resources/schemas/updates.schema.json`：按 updates.json 结构定义
  （latest / recommended / history，release = {version, date, desc}，
  history 键即版本号），draft-07，风格对齐 launcher.schema.json。
- 文档：docs/overview.md 新增"资源与清单文件"节；
  docs/history/updates-schema.md 记录结构与状态（无发布版，未接入代码）。

## 2026-12-11 Schema 地址改 raw.githubusercontent + 编辑器接入

- 三个 Schema（launcher / updates / i18n）的 `$id` 改为
  `https://raw.githubusercontent.com/NTS-Official/EzMinecraftLauncher/main/resources/schemas/*.json`
  （无独立 dev 站点）。
- Zed `settings.json` 的 `lsp.json-language-server` 增加 schema 映射：
  `**/updates.json`、`**/resources/i18n/*.json`，启用 `schemaDownload`。
- 仓库根新增 `taplo.toml`：`launcher.toml` 与示例文件关联到
  `launcher.schema.json`。
- 文档：overview.md、docs/history/updates-schema.md 同步。

## 2026-12-11 编辑器配置（Zed tasks / debug）

- `.zed/tasks.json` 六个任务：`zig build`、`zig build run`、`zig build test`
  （`--summary all`）、`zig build (ReleaseSafe)`、`zig fmt (current file)`、
  `zig fmt --check`；cwd 统一 `$ZED_WORKTREE_ROOT`，运行前 `save: all`，
  `run` 用独立终端，其余复用当前终端并保留输出。
- `.zed/debug.json` 两个 CodeLLDB 配置：`Debug EzMinecraftLauncher`
  （`build` 先执行 `zig build` 产出 Debug 版 exe 再 launch，指定 program/cwd）
  与 `Attach to EzMinecraftLauncher`（按 program 附加到运行中的实例）。
- 文档：overview.md「构建与运行」增加「编辑器（Zed）」小节，列任务与调试配置。
- 验证：两份 JSON 经 `ConvertFrom-Json` 解析通过（6 / 2 条）；任务命令实测
  `zig build test --summary all` 8/8 steps、`zig fmt --check build.zig src` 退出 0；
  `zig-out\bin\EzMinecraftLauncher.exe` 存在，与 debug 配置路径一致。
- 未验证：GUI 断点在 Zed 内实际命中（需要编辑器会话）；CodeLLDB 在 ARM64
  Windows 不可用（x64 不受影响）。
