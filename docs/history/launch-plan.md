# 加载器无关启动计划（launch_plan.zig）

## 目标

在“版本元数据”与“启动机器”之间立一条边界：Mojang 版本 JSON 的语义
（规则、Gradle 坐标、旧版 natives 映射、参数模板）在规划器里一次性消耗
完毕，产出自包含的 `LaunchPlan`；下载、解压、资源校验、命令组装全部只读
计划字段。此后接入新的元数据来源（尤其是第三方加载器，如未来的
Cleanroom）时，只要能产出 `LaunchPlan`，就能复用整条安装与启动管线。

## 数据形态

- `LibraryPlan{ rel_path, url?, sha1?, size? }` — classpath 库；`url == null`
  表示无下载源，执行器当“仅本地”处理。
- `ClientPlan{ url, sha1?, size? }` — 客户端 jar；计划里为 null 时执行器
  仍要求本地存在该 jar。
- `LogPlan{ argument, file_id, url, sha1? }` — log4j 配置；`argument` 保留
  `${path}` 模板由执行器替换。
- `AssetPlan{ index_id, index_url?, index_sha1?, index_size?, legacy_hint }`
  — 资源索引元数据；`legacy_hint` 只标记 `legacy` / `pre-1.6` 这类旧式
  索引 id，`virtual` / `map_to_resources` 的最终判定仍由执行器读索引本身。
- `NativePlan = union(enum)`：
  - `none` — 26.x：natives 是 classpath jar，LWJGL 自行解压；
  - `extract` — 1.13 前：`[]NativeArtifact`，启动前解压到
    `${natives_directory}` 且不上 classpath（携带 `extract.exclude`）；
  - `custom` — `Custom{ kind, jars, flags }`，原样携带给识别它的执行器；
    vanilla 规划器不产生它，vanilla 执行器按 `none` 对待（穷尽 switch）。
- `LaunchPlan` — 汇总以上 + `version_id/type_/main_class/java_major` +
  `natives_dir` + `game_dir` + 已按规则过滤、未展开的 `jvm_args` /
  `game_args`。

## 职责划分

- `planLaunch(arena, dirs, version, version_id, game_dir, target)`：
  唯一规划器，规则过滤、natives 方案、参数收集都在这里完成。
- `pipeline.prepareFiles(arena, allocator, plan, dirs, mirror, progress)`：
  安装与启动共用的文件准备执行器；签名不再接受版本对象。
- `pipeline.run`：解析 → `planLaunch` → `prepareFiles` → 变量展开 → 命令
  组装 → spawn，全部只读计划字段；旧式虚拟索引把 `${game_assets}` 指到
  `assets/virtual/<id>/`（`Prepared.game_assets_override`）。
- `installer.install`：与启动共用规划→准备路径。

## 状态

- 已验证：`zig fmt --check src` 退出 0；`zig build test` 193/193 通过；
  `zig build` 通过。
- 未验证：真机联网安装/启动旧版（1.x 与 pre-1.6）的全流程，需要网络环境。
