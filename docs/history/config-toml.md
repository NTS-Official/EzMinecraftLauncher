# 配置迁移到 launcher.toml

日期：2026-12-11

## 背景

启动器配置原为扁平 `config.json`（schema 字段 + 平铺键）。仓库已有
`resources/schemas/launcher.schema.toml` 描述的 TOML 文档体系，配置改为
读写 `launcher.toml`，结构对齐该模式。

## 变更

- `build.zig.zon` / `build.zig`：引入 `toml` 依赖
  （sam701/zig-toml，zig-0.17 分支），emcl 模块导入。
- `src/core/storage/config.zig` 重写：
  - 分组结构 `[properties]`、`[settings]`、`[auth]`、`[jvm]`，字段与模式
    一一对应；模式未覆盖的启动器自有字段放在 `[launcher]` 组
    （game_root、selected_instance、check_assets、log_level）。
  - 新枚举 `Language`（system/zh_cn/zh_tw/en_us/zh_cn_gpt）、`AuthMode`
    （offline/microsoft/third_party）、`RenderMode`（hybrid/gdi）。
  - `load`：toml 缺失或损坏时先尝试一次性迁移同目录旧 `config.json`
    （损坏回退默认值）；未知键忽略；`sanitize` 钳制
    （mem 512–65535、concurrent_threads 0–63、schema_version 0→1）。
  - `save`：tmp + 原子替换；写出由模块直出（toml 库序列化器对字符串
    列表只写首个元素，故弃用其序列化）。
- 调用点：`src/ui/winui3/shell.zig` 全部改用 `cfg.auth.*` / `cfg.settings.*`
  / `cfg.jvm.*` / `cfg.properties.*` / `cfg.launcher.*`；`src/main.zig`
  诊断包配置文件名与 `src/core/base/logging.zig` 诊断测试改用
  `launcher.toml`。
- 文档：`docs/core/storage.md` 重写 config 节；`docs/overview.md`、
  `docs/core/java.md` 中的 config.json 引用更新。

## 用法

```zig
var cfg = try mcl.config.load(allocator, config_path);
defer cfg.deinit(allocator);
cfg.jvm.mem = 4096;
try mcl.config.save(allocator, cfg, config_path);
```

配置文件为 `<启动器数据目录>\launcher.toml`；旧 `config.json` 首次启动
自动迁移，之后保留原样不再读取。

## 验证

`zig build test`（176 通过）、`zig build`（退出 0）、`zig fmt --check`。

---

## 2026-12-11 按 schema 对齐

schema 更新后（新增 `settings.log`、`settings.log_level`、
`downloading_concurrent_threads`，`jvm.use_discrete_settings`），配置实现
同步对齐：

- `settings.log_level`（启动器自身日志，与游戏日志无关）移入
  `[settings]`，枚举标签改为模式的大写 `DEBUG/INFO/WARN/ERROR`；旧
  `config.json` 的小写值经 `LegacyLogLevel` 映射。
- `settings.log` 接线到 `Logger`：关闭时 `disabled = true`，日志文件停写，
  UI 日志页的实时监听保留；`settings.log_level` 映射 `Logger.min_level`。
- `jvm.use_discrete` 更名 `use_discrete_settings`；`jvm.mem` 收窄为 u16
  （模式 `u16`），UI 写入点用 `std.math.cast`/`@intCast(clamp)` 适配。
- `dont_bother_me_pls` 语义明确：禁用 Prism 式启动前正版账号检查（该检查
  尚未实现，先保留开关）。
- `launcher.schema.json` 的相关 description 更新。

---

## 2026-12-11 移除旧配置迁移

启动器没有发行版、近期无发布打算，`config.json` → `launcher.toml` 迁移
路径整体移除：

- `load` 缺文件或空文件直接返回默认值；`loadLegacyOrDefaults`、
  `loadLegacyJson`、`LegacyConfig`、`LegacyLogLevel` 与 `jsonz` 导入删除。
- 迁移测试移除；文档同步。

---

## 2026-12-11 配置模式 v2（[launch] / [instances]）

对齐 `launcher.schema.toml` 的六组结构，`schema_version` 升到 2：

- 新增 `[launch]`（`check_resources` 接管资源校验全局开关、
  `auto_completion` 控制启动时自动下载补齐）与 `[instances]`
  （`directories` 托管目录列表、`selected` 当前目录、`auto_parse`）；
  `[launcher]` 只剩 `selected_instance`。
- 旧版式文档不做迁移（1.0 之前不转换旧 toml）：v1 的
  `[launcher].game_root` / `check_assets` 键一律忽略，缺失组回落默认值，
  `schema_version` 读入后标记为当前版本，下次保存写出 v2 结构。
- `pipeline` 增加 `auto_complete` 启动选项（false = 只检查不下载），
  UI 设置页与 CLI `--no-auto-complete` 接线；游戏根目录改走
  `[instances].directories` + `selected`。
- 测试：v1 文档忽略旧键回落、无 `[instances]` 兜底默认根目录、列表外
  selected 清空回落；修复 `sanitize` 漏释放 selected 与 emit 缺
  `directories = ` 键名两处缺陷。
