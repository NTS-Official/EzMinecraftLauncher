# core/base

core 的基础设施层：进程 I/O、阻塞式文件封装、跨平台目录扫描原语与结构化日志。
依赖方向：本组只被 core 其他分组与上层使用，不依赖任何其他 core 分组。

## io.zig

进程级 `std.Io` 与环境变量的注入点。

- `install(io: std.Io, environ: ?*const std.process.Environ) void`：在 `main` 里调用一次，
  把 `init.io` 与 `init.minimal.environ` 存为进程单例。之后所有 core 模块通过
  `get()` 取回 `std.Io`，因此 core 不依赖 Zig 入口的隐式全局状态。
- `get() std.Io`：返回注入的 I/O 实例。
- `getEnvVarOwned(allocator, name) ![]u8`：读取环境变量，返回调用方持有的拷贝；
  未设置时返回 `error.EnvironmentVariableNotFound`。封装了 Windows ANSI/UTF-8 差异。

## io_fs.zig

`std.Io.Dir` / `std.Io.File` 的阻塞式跨平台封装，统一错误集合与打开选项，
供 core 各模块在任意平台编译。

- `File` / `Dir` / `Iterator` / `Walker`：分别包装打开、读写、目录迭代与递归遍历，
  资源以 `close()` 显式释放（`defer dir.close()`）。
- `cwd()`：当前目录的 `Dir` 句柄。
- `openDirAbsolute(io, path, options)`、`createFileAbsolute(io, path, options)`：
  绝对路径的目录/文件操作入口。

## win_fs.zig

core 内部使用的最小 kernel32 声明，**不导出到 `mcl` 根**，非 Windows 平台不会引用。

- `scanHexBucket(io, dir, prefix, out)`：按前缀（资源对象哈希前两位）一次性枚举目录，
  使用 `FIND_FIRST_EX_LARGE_FETCH` 快速填充 `DiskMap`（名 → SHA-1）。
  用于资源校验时把数千个对象文件名一次读入内存比对。
- `hexNameToHash(name) ?[20]u8`：`aabbcc…` 文件名转 20 字节哈希。
- `recordEntry(map, allocator, name, hash)`：DiskMap 写入。
- `moveReplace(io, from, to)`：`MoveFileExW(MOVEFILE_REPLACE_EXISTING)` 原子落盘。
- `utf16Path(allocator, u8_path) ![]u16`：UTF-8 → UTF-16 路径转换。

## logging.zig

结构化日志：环形监听器缓冲 + 轮转文件 + 诊断导出。

```zig
var logger = try mcl.logging.Logger.init(allocator, launcher_dir, .info);
defer logger.deinit();
logger.log(.info, "java", "运行时 {s}（Java {d}）", .{ path, major });
```

- 文件默认写到 `<目录>\launcher.log`，单文件 2 MiB，最多轮转 5 个
  （`launcher.1.log` …）；时间戳为 UTC。
- `addListener(listener)` / `removeListener(listener)`：最多 8 个监听器；
  日志文件尚未打开（首轮分配）时监听器记录会被丢弃，文件里仍然有。
- `setMinLevel(level)`：运行时调整输出阈值。
- `formatTimestamp(buffer, ms)`：UTC 毫秒 → `HH:MM:SS.mmm`。
- `exportDiagnostics(allocator, out_path) !void`：写 `diagnostics.txt`
  （系统信息、配置、最近日志尾部）。
- `stdLogFn`：供 `std.log` 重定向到本模块。
