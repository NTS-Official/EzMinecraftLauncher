# core/launch

启动阶段：参数展开 → 进程创建 → 准备流程编排。
依赖：`core/base`、`core/storage`、`core/net`、`core/game`、`core/java`、`core/auth`。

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
  `check_assets`、`mirror`（`MirrorConfig`，默认仅官方源）。
- 阶段顺序（`Stage` 枚举，进度经 `Progress.publish(Event)` 上报）：
  读版本 → 检查库/客户端/资源 → 下载缺失项（并发调度）→ 校验资源 →
  解压本地库（仅旧版）→ 构建命令 → 启动。
- `progress.requestCancel()`：协作取消，下载批次间检查；`isCancelled()` 查询。
- `Outcome`：`command`（最终 argv）、`java`（选中的运行时）、`downloaded` /
  `bytes`、`assets_total` / `assets_missing`，用完 `deinit`。
- 启动后 `pipeline.run` 在工作线程阻塞等待游戏退出（不阻塞 UI）；
  退出码非零时日志提示并列出 crash-reports 里最新的报告。
