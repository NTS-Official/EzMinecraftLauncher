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

共享游戏根目录存放 `versions`、`libraries`、`assets` 和日志配置。`--root` 只切换游戏根目录；Java 和实例仍归启动器数据目录管理。旧版镜像在 `assets\virtual\<索引>`，早期版本还会在实际游戏工作目录里建立 `resources`。未关联外部目录的实例写入自己的 `minecraft` 目录。

## config.zig

launcher.toml 的读写：原子写入、未知键容忍、数值钳制。
文档结构对齐 `resources/schemas/launcher.schema.toml`：六个模式组
`[properties]`、`[settings]`、`[auth]`、`[jvm]`、`[launch]`、`[instances]`，
外加尚未纳入模式的 `[launcher]` 组（仅存侧边栏选中的实例 id）。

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
| properties | `schema_version` | 整数 | 2 | 文档版本，0 读入后修复 |
| settings | `theme` | `Theme` | `.system` | `system` / `light` / `dark` |
| settings | `nav_style` | `NavStyle` | `.left` | 导航样式：`left` / `top` |
| settings | `follow_accent` | 布尔 | `true` | 跟随系统强调色 |
| settings | `after_launch` | 枚举 | `keep` | `keep` 保持窗口，`tray` 托盘，`hide` 隐藏 |
| settings | `forward_log` | 布尔 | `false` | 下次启动时转发游戏输出 |
| settings | `mirror_base` | 字符串 | `""` | 资源镜像 HTTPS 根地址，空值使用官方源 |
| settings | `element_sound` | 布尔 | `false` | 交互音效开关 |
| settings | `dpi_awareness` | 布尔 | `true` | `true` = PerMonitorV2 感知；`false` = 不感知（DWM 位图拉伸）。UI 启动时、首窗口之前由 `system.setProcessDpiAwareness` 应用，改动需重启生效 |
| settings | `log` | 布尔 | `true` | 启动器自身日志开关，与游戏日志无关 |
| settings | `log_level` | `LogLevel` | `.INFO` | `DEBUG` / `INFO` / `WARN` / `ERROR`（启动器自身） |
| settings | `auto_update` | 布尔 | `false` | 仅存不生效（自动更新未实现） |
| settings | `auto_checkupdate` | 布尔 | `true` | 仅存不生效（更新检查未实现） |
| settings | `downloading_concurrent_threads` | 整数 | 0 | 模式 u4，钳制到 0–63；下载线程池大小，启动与资源校验均已接线，0 = 自适应默认 |
| settings | `use_discrete_settings` | 布尔 | `false` | 仅存不生效（目录级 launcher.toml 覆盖未实现） |
| auth | `mode` | `AuthMode` | `.offline` | `offline` / `microsoft` / `third_party`；仅 offline 可用，mode 目前不参与启动决策 |
| auth | `dont_bother_me_pls` | 布尔 | `true` | 禁用 Prism 式启动前正版账号检查（该检查尚未实现，先保留开关） |
| auth | `offline_usernames` | 字符串列表 | `[]` | 离线用户名列表；UI 保存用户名时去重追加 |
| auth | `selected_offline_username` | 字符串 | `"Player"` | 离线用户名 |
| jvm | `auto` | 布尔 | `true` | 自动为选定实例挑合适的 JRE；关闭且未显式选择时启动直接拒绝（不静默全机搜索） |
| jvm | `use_discrete_settings` | 布尔 | `true` | 仅存不生效（目录级 JVM 设置未实现） |
| jvm | `mem` | 整数 | 2048 | MiB，钳制到 512–65535 |
| jvm | `paths` | 字符串列表 | `[]` | 预找到的 JRE exe 路径；扫描/手动扫描合并后写回，下次启动优先探测 |
| jvm | `selected` | 字符串 | `""` | 非空优先使用此路径，清空后按 `auto` 设置选择 |
| jvm | `custom_args` | 字符串 | `""` | 空格分隔，引号内保留原样 |
| launch | `check_resources` | 布尔 | `true` | 全局资源校验开关；实例自己的 `instance.json` `check_assets` 优先 |
| launch | `auto_completion` | 布尔 | `true` | 关闭后启动只检查缺失文件，不再下载补齐 |
| instances | `directories` | 字符串列表 | `[]` | 托管的游戏目录；首项是主根目录 |
| instances | `selected` | 字符串 | `""` | 当前游戏目录；空 = 列表首项 |
| instances | `auto_parse` | 布尔 | `true` | 启动时解析目录发现版本与实例 |
| launcher | `selected_instance` | 字符串 | `""` | 实例 id |

- `defaults()`：默认配置（主根目录取平台默认路径）。
- `sanitize(allocator)`：读取后钳制越界值；列表外的 `selected` 释放并清空
  （表示回退主根目录）。
- `setActiveRoot(allocator, root)`：把 `root` 设为当前游戏目录——写入
  `selected`，缺成员时追加进 `directories`；调用方随后保存。
- `load`：文件缺失或为空时写入并解析内置首启文档（见下）；文件里没有
  `[instances]` 时以平台默认根目录兜底；`save`：`<path>.tmp` + 原子替换；
  未知 TOML 键忽略。
- 首启文档：release 构建内嵌 `resources/examples/launcher_release.toml`，
  debug 构建内嵌 `launcher_debug.toml`（构建系统经 `config_template` 模块
  复制内嵌；`@embedFile` 无法到达模块根之外）。首次运行时原文写入磁盘，
  示例横幅注释保留到下次保存；示例缺的组按默认值补齐。
- 旧版式文档不做迁移：1.0 之前的键位变化（如 `[launcher].game_root`、
  `check_assets`）一律忽略，缺失的组回落默认值；`properties.schema_version`
  读入后统一标记为当前版本，下次保存写出。
- `configPath(allocator, dir)`：`<dir>\launcher.toml` 拼接。
- `settings.log` 关闭时 `Logger` 不再写 `launcher.log`（调试页的实时日志
  监听不受影响）；`settings.log_level` 映射为 `Logger.min_level`。
- 写出由本模块直出（外部 `toml` 序列化器会丢失字符串列表的后续元素）。

## instances.zig

实例存储：每个实例一个目录，配置与游戏数据隔离。

```
<启动器数据目录>\instances\<id>\instance.json
<启动器数据目录>\instances\<id>\minecraft\     ← 实例游戏目录
```

```zig
var store = try mcl.instances.Store.init(allocator, launcher_dir);
defer store.deinit();
const list = try store.list(allocator);
defer mcl.instances.Store.freeList(allocator, list);
```

- `Instance` 字段：`id`（目录名，即稳定标识）、`name`、`version_id`、`jvm_args`、
  `java_path`（空 = 沿用全局）、`memory_mb`（0 = 沿用全局）、`check_assets`、`created_ms`。
- `store.list(allocator)` 返回按创建时间排序的实例列表；`freeList` 释放。
- `store.create(allocator, name, version_id) !Instance`：id 由 `slugify(name)` + 日期生成，冲突时追加序号。
- `store.load(allocator, id)` / `store.save(allocator, &instance)` / `store.remove(allocator, id)` / `store.duplicate(allocator, id, new_name)`。
- `store.jsonPath(allocator, id)`：`instance.json` 路径；`instance.minecraftDir(allocator, store.root)`：
  解析实例游戏目录，外部路径不存在时返回错误。`external_path` 为空使用内部目录。`external_mode` 取 `game_only` 或 `full`，分别对应仅关联游戏数据和关联完整安装。解除关联只移除本地记录。
- `resolution` 为 `[宽, 高]` 或 `null`。剪贴板格式为 `{"version":1,"settings":{"resolution":[1280,720]}}`，可选字段 `name`、`memory`、`java`、`assets`、`resolution`、`jvm`。
