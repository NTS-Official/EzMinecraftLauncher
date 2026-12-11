# core/storage

启动器自有数据的持久化：目录布局、launcher.toml、实例存储。
依赖：`core/base`（io、io_fs、logging）、外部 `toml`（解析）。

## paths.zig

游戏目录与启动器数据目录布局。

- `defaultRoot() ![]u8`：游戏根目录，返回 `%APPDATA%\.minecraft`（调用方持有，需 free）。
- `resolveLauncherDataDir(allocator, executable_path, local_app_data) ![]u8`：
  启动器数据目录。默认 `%LOCALAPPDATA%\EzMinecraftLauncher`；可执行文件名（不含扩展名）
  包含 `portable`（不区分大小写）时返回 `<可执行文件目录>\data`，数据完全随目录走。
- `launcherDataDirForSelf(allocator) ![]u8`：`resolveLauncherDataDir` 的便捷形式，
  自行解析当前进程路径与 LOCALAPPDATA。
- `GameDirs`：游戏目录布局（`root`、`versions`、`assets`、`objects`、`libraries`、
  `assets_index`、`skins` 等），由 `pipeline` 侧打开；用完 `deinit` 释放。

| 数据 | 位置 |
| --- | --- |
| 配置 | `<启动器数据目录>\launcher.toml` |
| 日志 | `<启动器数据目录>\launcher.log` |
| 运行时 | `<启动器数据目录>\runtimes\<组件>\` |
| 实例 | `<启动器数据目录>\instances\<id>\` |
| 诊断包 | `<启动器数据目录>\diagnostics.txt` |

## config.zig

launcher.toml 的读写：原子写入、未知键容忍、数值钳制。
文档结构对齐 `resources/schemas/launcher.schema.toml`：四个模式组
`[properties]`、`[settings]`、`[auth]`、`[jvm]`，外加尚未纳入模式的
`[launcher]` 组。

```zig
var cfg = try mcl.config.load(allocator, config_path);
defer cfg.deinit(allocator);
cfg.jvm.mem = 4096;
try mcl.config.save(allocator, cfg, config_path);
```

`Config` 按组访问，字段与模式一一对应：

| 组 | 字段 | 类型 | 默认值 | 说明 |
| --- | --- | --- | --- | --- |
| properties | `language` | `Language` | `.system` | `system` / `zh_cn` / `zh_tw` / `en_us` / `zh_cn_gpt`；`zh_tw`、`zh_cn_gpt` 暂用 zh_cn 文案 |
| properties | `schema_version` | 整数 | 1 | 文档版本，0 读入后修复 |
| settings | `theme` | `Theme` | `.system` | `system` / `light` / `dark` |
| settings | `render_mode` | `RenderMode` | `.hybrid` | `hybrid` / `gdi` |
| settings | `dpi_awareness` | 布尔 | `true` | |
| settings | `log` | 布尔 | `true` | 启动器自身日志开关，与游戏日志无关 |
| settings | `log_level` | `LogLevel` | `.INFO` | `DEBUG` / `INFO` / `WARN` / `ERROR`（启动器自身） |
| settings | `auto_update` | 布尔 | `false` | |
| settings | `auto_checkupdate` | 布尔 | `true` | |
| settings | `downloading_concurrent_threads` | 整数 | 0 | 模式 u4，钳制到 0–63 |
| settings | `use_discrete_settings` | 布尔 | `false` | |
| auth | `mode` | `AuthMode` | `.offline` | `offline` / `microsoft` / `third_party` |
| auth | `dont_bother_me_pls` | 布尔 | `true` | 禁用 Prism 式启动前正版账号检查（该检查尚未实现，先保留开关） |
| auth | `offline_usernames` | 字符串列表 | `[]` | 离线用户名列表 |
| auth | `selected_offline_username` | 字符串 | `"Player"` | 离线用户名 |
| jvm | `auto` | 布尔 | `true` | |
| jvm | `use_discrete_settings` | 布尔 | `true` | |
| jvm | `mem` | 整数 | 2048 | MiB，钳制到 512–65535 |
| jvm | `paths` | 字符串列表 | `[]` | 候选 java 路径 |
| jvm | `selected` | 字符串 | `""` | 空 = 自动选择 |
| jvm | `custom_args` | 字符串 | `""` | 空格分隔，引号内保留原样 |
| launcher | `game_root` | 字符串 | `""` | 空 = `%APPDATA%\.minecraft` |
| launcher | `selected_instance` | 字符串 | `""` | 实例 id |
| launcher | `check_assets` | 布尔 | `true` | 资源文件校验 |

- `defaults()`：默认配置；`sanitize()`：读取后钳制越界值。
- `load`：文件缺失或为空返回默认值；`save`：`<path>.tmp` + 原子替换；
  未知 TOML 键忽略。
- `configPath(allocator, dir)`：`<dir>\launcher.toml` 拼接。
- `settings.log` 关闭时 `Logger` 不再写 `launcher.log`（UI 日志页的实时
  监听不受影响）；`settings.log_level` 映射为 `Logger.min_level`。
- 写出由本模块直出（外部 `toml` 序列化器会丢失字符串列表的后续元素）。

## instances.zig

实例存储：每个实例一个目录，配置与游戏数据隔离。

```
<启动器数据目录>\instances\<id>\instance.json
<启动器数据目录>\instances\<id>\minecraft\     ← 实例游戏目录
```

```zig
var store = mcl.instances.Store.init(allocator, launcher_dir);
defer store.deinit();
const list = try store.list();
defer store.freeList(list);
```

- `Instance` 字段：`id`（目录名，即稳定标识）、`name`、`version_id`、`jvm_args`、
  `java_path`（空 = 自动）、`memory_mb`（0 = 沿用全局）、`check_assets`、`created_ms`。
- `Store.list()` 返回按创建时间排序的实例列表；`freeList` 释放。
- `create(name, version_id) !Instance`：id 由 `slugify(name)` + 日期生成，冲突时追加序号。
- `load(id)` / `save(instance)` / `remove(id)` / `duplicate(id, new_name)`。
- `jsonPath(allocator, id)`：`instance.json` 路径；`minecraftDir(store_root, id)`：
  实例游戏目录。
