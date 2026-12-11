# core/game

Mojang 清单领域：版本 JSON、远程版本目录、资源索引、本地库解压、官方运行时。
依赖：`core/base`、`core/net`（下载走 `download` / `scheduler`）。

## version.zig

版本 JSON 解析与规则求值（arena 持有，解析结果随 arena 释放）。

- `Version.parse(arena, json_bytes) !Version`：解析 `libraries`、`rules`、
  `arguments`（游戏与 JVM 两组）、`assetIndex`、`javaVersion`、`mainClass`。
  仅支持 26.x 的新式 arguments 格式。
- `rulesAllow(rules, target) bool` / `ruleResult(rule, target) ?bool`：
  os/arch/feature 规则求值；`rulesHaveFeatures(rules)`：是否含 feature 条件。
- `collectArgs(allocator, entries, target)`：按规则展开参数列表（调用方持有）。
- `parseGradle(name) !Gradle`：Gradle 坐标 `group:artifact:version[:classifier]` 拆解，
  决定库文件落盘路径与是否进 classpath。
- `currentOs()` / `currentArch()` / `osName(os)` / `Target`：平台判定。

## version_manifest.zig

远程版本目录（`version_manifest_v2.json`）的下载、解析与版本 JSON 安装。
所有字符串由调用方 arena 持有；目录大 JSON 的字节在解析后立即释放。

- `Kind`：`release / snapshot / old_beta / old_alpha / other`，`fromString` / `key`。
- `Entry`：目录一行（`id`、`kind`、`url`、可选 `sha1`、`release_time`）；
  `Catalog`：`latest_release` / `latest_snapshot` + `entries`。
- `parseCatalog(arena, bytes) !Catalog`：`jsonz.dom` 解析，跳过坏行与缺失字段。
- `fetchCatalog(allocator, arena, url)`：下载（16 MiB 上限）+ 解析。
- `findEntry(catalog, id) ?Entry`：按版本号精确匹配目录行。
- `installVersion(allocator, dirs, url, sha1)` /
  `installVersionFromBody(…, body, expected_sha1)`：下载一个版本 JSON，
  校验官方 SHA-1 后原子写入 `versions/<id>/<id>.json`（id 含路径分隔符或
  缺字段即拒绝），返回 `InstalledVersion{ id, inherits_from }`（调用方持有）。

## assets.zig

资源索引（asset index → objects 映射）。

- `Index.parse(arena, json_bytes) !Index`：解析 `objects` 表；
  `AssetEntry`：对象名 + SHA-1（`decodeHexSha1` 校验十六进制合法性）。
- `collectMissing(allocator, index, objects_root) ![]AssetEntry`：
  与 `objects\<hash 前两位>\` 现有文件比对（Windows 用 `win_fs.scanHexBucket` 批量扫描），
  返回缺失/损坏对象列表（调用方持有）。

## natives.zig

本地库解压——仅旧版本（带 `"natives": {…}` 映射的库）需要。

- `wipeAndExtract(allocator, natives_dir, jar_paths) !ExtractResult`：
  清空 `natives_dir` 后逐个解压 jar 内的 `.dll`/`.so`（覆盖写，跳过重复条目），
  返回解压数量。
- `listJars(allocator, dir_path) ![][]const u8`：列目录下的 jar（调用方持有）。

26.x 没有旧式映射：它的 `:natives-windows` 制品是普通 classpath jar，游戏自己解压到
`natives/lwjgl` 等子目录，走完整流程时本模块不产生任何解压动作。

## runtime.zig

Mojang 官方 Java 运行时的元数据与安装。

- 元数据链：`https://launchermeta.mojang.com/v1/products/java-runtime/2/all.json`
  （平台 → 组件 → manifest URL）→ `piston-meta` 上的组件 manifest
  （每个文件带 `downloads.raw.{url, sha1, size}`）。
- `manifestUrlFor(allocator, index_json, component, platform)` /
  `versionNameFor(allocator, index_json, component, platform)`：从索引解析
  manifest URL / 运行时版本号。
- `parseManifest(allocator, component, version_name, manifest_json) !Plan`：
  解析文件清单（arena 持有）；`fetchPlan(allocator, component, options)`：
  一站式取回完整 Plan。
- `install(allocator, launcher_dir, plan, options) !InstallResult`：
  逐文件下载到 `<launcher_dir>\runtimes\<组件>\`，`.part` + SHA-1 + 原子改名落盘。
- `componentOf(version_json)`：从版本 JSON 的 `javaVersion.component` 提取组件名
  （如 `java-runtime-epsilon`）。
- `fileHasSize(dest, size)`：已存在且尺寸一致时跳过下载。
