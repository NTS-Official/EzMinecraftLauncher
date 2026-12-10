# core/storage

启动器自有数据的持久化：目录布局、config.json、实例存储。
依赖：`core/base`（io、io_fs、logging）。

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
| 配置 | `<启动器数据目录>\config.json` |
| 日志 | `<启动器数据目录>\launcher.log` |
| 运行时 | `<启动器数据目录>\runtimes\<组件>\` |
| 实例 | `<启动器数据目录>\instances\<id>\` |
| 诊断包 | `<启动器数据目录>\diagnostics.txt` |

## config.zig

config.json 的读写：原子写入、未知字段容忍、数值钳制。

```zig
var cfg = try mcl.config.load(allocator, config_path);
defer cfg.deinit(allocator);
cfg.memory_mb = 4096;
try mcl.config.save(allocator, &cfg, config_path);
```

| 字段 | 类型 | 默认值 | 说明 |
| --- | --- | --- | --- |
| `schema` | 整数 | 1 | 模式版本 |
| `theme` | `Theme` | `.system` | `system` / `light` / `dark` |
| `language` | `Language` | `.system` | `system` / `zh_cn` / `en_us` |
| `game_root` | 字符串 | `""` | 空 = `%APPDATA%\.minecraft` |
| `username` | 字符串 | `"Player"` | 离线用户名 |
| `selected_instance` | 字符串 | `""` | 实例 id |
| `java_path` | 字符串 | `""` | 空 = 自动选择 |
| `memory_mb` | 整数 | 2048 | 钳制到 512–65536 |
| `jvm_args` | 字符串 | `""` | 空格分隔，引号内保留原样 |
| `check_assets` | 布尔 | `true` | 资源文件校验 |
| `log_level` | `LogLevel` | `.info` | `debug` / `info` / `warn` / `err` |

- `defaults()`：默认配置；`sanitize()`：读取后钳制越界值。
- `load`：文件缺失返回默认值；`save`：`<path>.tmp` + 原子替换；未知 JSON 字段忽略。
- `configPath(allocator, dir)`：`<dir>\config.json` 拼接。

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
