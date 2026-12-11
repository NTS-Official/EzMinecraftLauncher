# core/launch

启动阶段：计划构建 → 参数展开 → 进程创建 → 准备流程编排。
依赖：`core/base`、`core/storage`、`core/net`、`core/game`、`core/java`、`core/auth`。

## launch_plan.zig

加载器无关的启动计划：Mojang JSON 语义到此为止，之后的下载/启动机器
只读计划字段。计划里的全部字符串都活在调用方传入的 arena 里，释放
arena 即释放整个计划，没有 deinit。

```zig
const plan = try mcl.launch_plan.planLaunch(
    arena, &dirs, version, "1.7.10", game_dir, mcl.version.Target.current(),
);
```

- `planLaunch(arena, dirs, version, version_id, game_dir, target) !LaunchPlan`：
  把 `version.parse` 的结果规划成自包含数据——规则过滤后的 classpath
  （`[]LibraryPlan`：`rel_path` / `url` / `sha1` / `size`）、客户端 jar
  （`ClientPlan`）、native 方案（`NativePlan`）、参数模板（已按规则过滤，
  未展开）、log 配置（`LogPlan`）、资源索引元数据（`AssetPlan`，
  `legacy_hint` 标记 `legacy` / `pre-1.6` 这类旧式索引 id）、natives 目录
  与游戏目录。
- `NativePlan = union(enum)`：
  - `none` — 26.x 形态，natives 是普通 classpath jar，LWJGL 自行解压；
  - `extract` — 1.13 前形态，`[]NativeArtifact`（url/rel_path/sha1/size/
    extract.exclude），启动前解压到 `${natives_directory}` 且不上 classpath；
  - `custom` — 预留给第三方加载器（如未来的 Cleanroom）：`Custom{kind,
    jars, flags}` 原样携带，由识别它的执行器处理，vanilla 执行器当 `none`
    对待。原版规划器永远不会产生 `custom`。
- 新的元数据来源只要能产出 `LaunchPlan`，就能复用整个下载与启动管线。

## args.zig

Mojang 参数模板展开（`${var}` 占位符）。

- `expand(allocator, input, vars, unknown) ![]u8`：展开单个参数；
  `unknown` 可选列表收集未提供的变量名。
- `expandAll(allocator, args, vars, unknown) ![][]const u8`：批量展开
  （调用方持有，用 `freeAll` 释放）。
- `Variables`：键值对集合（`auth_player_name`、`version_name`、`game_directory`、
  `natives_directory`、`library_directory`、`classpath` 等）。

## launch.zig

进程创建（`std.process.Child`）。

- `joinClasspath(allocator, entries, separator)`：拼接 classpath。
- `build(allocator, java_path, jvm_args, main_class, game_args) !Command`：
  组装 `java [jvm_args] -cp <classpath> <main_class> [game_args]` 命令行，
  `Command.render(allocator)` 可得到打印用完整命令。
- `spawn(allocator, argv, cwd) !std.process.Child`：以指定工作目录拉起子进程
  （游戏 cwd 必须是游戏根目录，资源/存档相对路径才正确）。
- `processId(child) u32`：子进程 pid（跨平台读取）。

## pipeline.zig

准备阶段编排，`--verify` / `--launch` 与 GUI 的 `校验并修复` 走同一条路径。

```zig
var progress = mcl.pipeline.Progress.init(allocator);
defer progress.deinit();
var outcome = try mcl.pipeline.run(arena, allocator, &dirs, .{
    .version_id = "26.3", .username = "Notch",
    .memory_mb = 4096, .extra_jvm_args = &.{},
}, &progress);
defer outcome.deinit(allocator);
```

- `Options`：`version_id`、`username`、`dry_run`（true = 走完准备但不 spawn），
  `game_dir?`（null = 实例/全局目录）、`memory_mb?`（null = JVM 默认）、
  `extra_jvm_args`（前插，用户参数优先于内置）、`java_path?`（null = `java.find`）、
  `check_assets`、`auto_complete`（false = 只检查缺失文件并报错
  `NoLibraries` / `NoClientJar`，不下载）、`mirror`（`MirrorConfig`，默认仅官方源）、
  `concurrent_threads`（下载线程池固定大小，0 = 调度器自适应默认；
  接 `settings.downloading_concurrent_threads`）。
- 阶段顺序（`Stage` 枚举，进度经 `Progress.publish(Event)` 上报）：
  读版本 → 规划 `launch_plan`（规则过滤、natives 方案、资源元数据）→
  检查库/客户端/资源 → 下载缺失项（并发调度）→ 校验资源 →
  解压本地库（仅旧版）→ 构建命令 → 启动。
- `prepareFiles(arena, allocator, plan, dirs, mirror, check_assets, auto_complete, concurrent_threads, progress) !Prepared`：
  安装与启动共用的文件准备阶段，只吃 `LaunchPlan`，不碰版本 JSON。
  `check_assets = false` 时整段跳过资源下载与校验（库、客户端、本地库仍照常）；
  `auto_complete = false` 时缺失文件直接失败、日志配置与资源校验也一并跳过；
  `concurrent_threads = 0` 时下载线程池用调度器默认，否则用该固定值；
  安装路径固定传 `true, true, 0`。`Prepared` 额外携带 `game_assets_override`：
  旧式虚拟索引会把 `${game_assets}` 指到 `assets/virtual/<id>/`。
- `progress.requestCancel()`：协作取消，下载批次间检查；`isCancelled()` 查询。
- `Outcome`：`command`（最终 argv）、`java`（选中的运行时）、`downloaded` /
  `bytes`、`assets_total` / `assets_missing`，用完 `deinit`。
- 启动后 `pipeline.run` 在工作线程阻塞等待游戏退出（不阻塞 UI）；
  退出码非零时日志提示并列出 crash-reports 里最新的报告。

## installer.zig

远程版本安装：把目录里的一行变成可玩版本，不做启动。

```zig
var progress = mcl.pipeline.Progress.init(allocator);
const outcome = try mcl.installer.install(arena, allocator, &dirs, entry.url, entry.sha1, &progress);
// outcome.version_id / outcome.inherits_from（arena 持有）/ outcome.prepared
```

- `install(arena, allocator, dirs, url, sha1, progress) !InstallOutcome`：
  ① 下载版本 JSON（`version_manifest.installVersion`，SHA-1 校验 +
  原子落盘）→ ② 用 `version.parse` 重新解析（与启动同一条解析路径）→
  ③ `launch_plan.planLaunch` 生成计划 → ④ `pipeline.prepareFiles` 备齐库、
  客户端 jar、log 配置、资源（新旧两种布局）与本地库。进度复用
  `pipeline.Progress` 的阶段与事件，UI 轮询逻辑与启动一致；不碰 Java、
  不创建进程。
- `listRemoteVersions(allocator, arena, manifest_url, kinds)`：
  取目录并按 `Kind` 过滤（`kinds` 为空 = 全部），返回 `Catalog`。
- `default_manifest_url`：官方目录地址；镜像提供同构 JSON 即可替换。
