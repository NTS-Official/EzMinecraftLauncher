# core/game

Mojang 清单领域：版本 JSON、远程版本目录、资源索引、本地库解压、官方运行时。
依赖：`core/base`、`core/net`（下载走 `download` / `scheduler`）。

## version.zig

版本 JSON 解析与规则求值（arena 持有，解析结果随 arena 释放）。

- `version.parse(arena, json_bytes) !Version`：解析 `libraries`、`rules`、
  `arguments`（游戏与 JVM 两组）、`assetIndex`、`javaVersion`、`mainClass`。
  旧版 `minecraftArguments` 拆成游戏参数并补 JVM 模板，保留 LaunchWrapper 入口。1.6.1、1.6.2、1.6.4 缺少 `javaVersion`，按 Java 8 / `jre-legacy` 处理。
- `rulesAllow(rules, target) bool` / `ruleResult(rule, target) ?bool`：
  os/arch/feature 规则求值；`rulesHaveFeatures(rules)`：是否含 feature 条件。
- `collectArgs(allocator, entries, target)`：按规则展开参数列表（调用方持有）。
- `parseGradle(name) !Gradle`：Gradle 坐标 `group:artifact:version[:classifier]` 拆解，
  决定库文件落盘路径与是否进 classpath。
- `currentOs()` / `currentArch()` / `osName(os)` / `Target`：平台判定。Windows 10/11 的 `^10\.` 规则和 `os.arch` 一起参与过滤。

## version_manifest.zig

远程版本目录（`version_manifest_v2.json`）的下载、解析与版本 JSON 安装。
所有字符串由调用方 arena 持有；目录大 JSON 的字节在解析后立即释放。

- `Kind`：`release / snapshot / old_beta / old_alpha / other`，`fromString` / `key`。
- `Entry`：目录一行（`id`、`kind`、`url`、可选 `sha1`、`release_time`）；
  `Catalog`：`latest_release` / `latest_snapshot` + `entries`。
- `parseCatalog(arena, bytes) !Catalog`：`jsonz.dom` 解析，跳过坏行与缺失字段。
- `fetchCatalog(allocator, arena, url)`：下载（16 MiB 上限）+ 解析。
- `isVanillaEntry` 同时检查版本号和类型；`listInstalled` 过滤本地目录并按数字倒序排列（1.10 在 1.9 前），不需要逐个读取版本 JSON。
- `findEntry(catalog, id) ?Entry`：按版本号精确匹配目录行。
- `installVersion(allocator, dirs, url, sha1)` /
  `installVersionFromBody(…, body, expected_sha1)`：下载一个版本 JSON，
  校验官方 SHA-1 后原子写入 `versions/<id>/<id>.json`（id 含路径分隔符或
  缺字段即拒绝），返回 `InstallResult{ id, inherits_from }`（调用方持有）。

## assets.zig

资源索引（asset index → objects 映射）。

- `assets.parse(arena, json_bytes) !Index`：解析 `objects` 表；
  `AssetEntry`：大小 + SHA-1（`decodeHexSha1` 校验十六进制合法性）。
- `collectMissing(allocator, index, objects_root) ![]AssetEntry`：
  与 `objects\<hash 前两位>\` 现有文件比对（Windows 用 `win_fs.scanHexBucket` 批量扫描），
  按 SHA-1 去重，返回缺失或大小不符的对象；同一哈希出现不同大小时报错。
- `parseWithPathedObjects` 保留每个逻辑名。`reconstructLegacy` 按索引标志将对象原子复制到虚拟资源目录和实例 `resources`；拒绝路径越界和链接跳转。`pre-1.6` 只有 `map_to_resources`，启动流程还会为 `--assetsDir` 建虚拟目录。

## natives.zig

本地库解压——仅旧版本（带 `"natives": {…}` 映射的库）需要。

- `wipeAndExtract(allocator, natives_dir, jars) !ExtractResult`：
  清空 `natives_dir` 后解压旧版 jar，遵守 `extract.exclude`，重复文件由后一个 jar 覆盖，
  返回解压数量。
- `listJars(allocator, dir_path) !std.ArrayList([]const u8)`：列目录下的 jar（调用方持有）。

26.x 没有旧式映射：它的 `:natives-windows` 制品是普通 classpath jar，游戏自己解压到
`natives/lwjgl` 等子目录，走完整流程时本模块不产生任何解压动作。

## runtime.zig

Mojang 官方 Java 运行时的元数据与安装。

- 元数据链：`runtime.all_manifest_url`
  （平台 → 组件 → manifest URL）→ `piston-meta` 上的组件 manifest
  （每个文件带 `downloads.raw.{url, sha1, size}`）。
- `manifestUrlFor(allocator, index_json, component, platform)` /
  `versionNameFor(allocator, index_json, component, platform)`：从索引解析
  manifest URL / 运行时版本号。
- `parseManifest(allocator, component, version_name, manifest_json) !Plan`：
  解析文件清单（arena 持有）；`fetchPlan(allocator, component, options)`：
  一站式取回完整 Plan。
- `install(allocator, launcher_dir, plan, options) !InstallResult`：
  并发下载到 `<launcher_dir>\runtimes\<组件>\`，核对清单和文件 SHA-1。仅复用大小与哈希都正确的文件，按清单创建目录及 Java 8 所需的零字节文件。下载中断时会留下 `.emcl-installing`，启动器跳过该目录；重新下载会复用已校验的文件，补齐后恢复识别。
- 运行时组件从 `pipeline.readVersion` 返回的 `java_component` 读取，图形界面和 CLI 共用。安装时识别到的 Java 路径保存在 `InstallResult`，由调用方释放。
