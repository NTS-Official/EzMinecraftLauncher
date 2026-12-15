# core/net

HTTP 传输与下载：抓取、二进制元数据缓存、镜像路由、SHA-1 校验落盘、并发调度。
依赖：`core/base`。Windows 并发后端 `win_http.zig` 仅内部使用，不导出到 `mcl` 根。

## http.zig

最简单的同步抓取（`std.http.Client` + Windows ROOT 证书）。

- `fetch(allocator, url, max_bytes) !Response`：GET 整个响应体，`Response.bytes`
  为调用方持有的拷贝（`deinit(allocator)` 释放），`max_bytes` 超限报错。
  默认超时 30 秒。
- `downloadFile(allocator, url, dest_path, expected_sha1, expected_size)`：
  fetch + SHA-1 校验 + 原子写入，适合小文件。
- `sha1Hex(bytes) [40]u8`：十六进制摘要。

## http_meta.zig

条件 GET 的二进制元数据缓存（版本清单等会变的小文件），文件头 `HMC1`。

```zig
var cache = try mcl.http_meta.Cache.load(allocator, cache_path);
defer cache.deinit();
const result = try mcl.http_meta.fetchCachedMetadata(
    allocator, transport, &cache, url, cache_path, .{}, now_sec);
defer result.deinit(allocator);   // outcome: .fresh / .revalidated / .cached
```

- 上限：512 条，ETag 128 字节、Last-Modified 64 字节。
- `fetchCachedMetadata` 流程：带 `If-None-Match` / `If-Modified-Since` 请求，
  `304` 命中缓存，`200` 覆盖缓存并保存。`FetchResult.bytes` 持有响应体。

## mirror.zig

镜像路由：镜像优先、官方回退，带主机健康表（连败冷却）。

- `ResourceKind`：`union(enum)` 描述资源类型（资源对象哈希对 / 库路径 / 其他 URL），
  决定候选 URL 的拼接方式。
- `MirrorRouter.init(config, health)` → `resolveCandidates(kind, url, ...)`：
  返回最多 4 个候选，官方源始终在列；`recordUrlFailure` / `recordUrlSuccess`
  更新健康状态。
- `HostHealthTable`：32 个槽位，连续失败 3 次进入冷却，15 秒起指数退避至 120 秒。
- `isOfficialHost(host)` / `urlHost(url)`：官方源判断与主机名提取。

## download.zig

流式 SHA-1 校验下载：`.part` + 原子改名，不整块进内存。

```zig
try mcl.download.ensureFile(allocator, url, dest, sha1, size,
    on_progress, prog_ctx, is_cancelled, cancel_ctx);
```

- `ensureFile`：目标已存在且尺寸一致时跳过（仍可校验 SHA-1）。
- `downloadToFile`：始终重新下载；≥1 MiB 的部分文件从断点续传（`Range`）。
- `fetchBody(allocator, url, max_bytes) ![]u8`：整块抓取（调用方持有）。
- `fetchJsonIntoArena(allocator, arena, url) !jsonz.dom.Document`：
  在 arena 中解析 JSON 文档；HTTP 响应体解析后立即释放。
- `verifyAndPublish(...)`：SHA-1/尺寸校验后把 `.part` 原子改名到目标路径。
- `partSize(path)` / `fileHasSize(path, size)`：断点与尺寸判断。
- 回调：`ProgressFn(done, total)`、`CancelFn`（返回 true 取消）。

## scheduler.zig

固定线程并发的批量下载调度。

```zig
const transport = try mcl.scheduler.defaultTransport(allocator);
defer transport.deinit(allocator);
const result = try mcl.scheduler.run(allocator, tasks, transport, .{
    .worker_count = 12, .max_retries = 2, .router = &router,
    .on_progress = onProgress, .is_cancelled = isCancelled,
});
if (result.first_failure) |failure| return failure.err;
```

- `run(allocator, tasks: []const DownloadTask, transport, options) !Result`：
  每个任务独立多源回退（镜像 → 官方）、断点续传、最多 2 次重试；
  `Result.first_failure` 带首个失败任务和原因，`failed_required` 记录必需项失败数。
- `DownloadTask`：`url`、`dest_path`、`expected_sha1?`、`expected_size?`、`required`、`tag`。
- `Options`：`worker_count`（默认 12，自动收敛到任务数）、`max_retries`、
  `router`、进度/取消回调。`on_published` 在文件校验并写入后报告累计成功数与字节数，运行时安装用它更新下载进度；多个线程回调可能乱序。
- `HttpTransport`：传输接口（`fetch(req, sink) !ResponseHead`）；
  `defaultTransport(allocator)` 在 Windows 上返回 WinHTTP 并发后端
  （见 `win_http.zig`），Worker 缓冲固定 64 KiB。
- `FileSink`：落盘 + 取消检查；`parseContentRange` / `parseRawHeaders`：响应解析。
