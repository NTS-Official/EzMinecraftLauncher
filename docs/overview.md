# EzMinecraftLauncher

一个用 **Zig + Win32 + D3D11 + DirectWrite** 手写的 Minecraft 启动器（离线模式）。
窗口、消息循环、合成交换链与 DirectComposition 由平台层自持，界面由
[D3D11 着色器与 DirectWrite](win/renderer.md) 绘制，视觉参照 WinUI 3 / Fluent Design，背景是真正的 DWM Mica。

当前范围：离线认证、26.x 版本解析与启动、实例（隔离存档目录、独立内存/JVM 参数/Java 路径）、
本机 Java 运行时枚举与手动选择（含 NTFS MFT 深度搜索）、Mojang 运行时自动下载、
设置持久化、结构化日志与诊断导出。

## 构建与运行

```powershell
zig build                 # 生成 zig-out\bin\EzMinecraftLauncher.exe
zig build run             # 直接运行
zig build test            # 核心、UI、DirectWrite 和 WARP 离屏绘制测试，无需窗口
zig build test-ui         # 单独测试 fluent 和双页示例
zig build shaders         # 只编译 HLSL
zig build -Doptimize=ReleaseSmall
zig build -Doptimize=ReleaseSmall -Dd3d11-driver=warp --prefix zig-out/warp
```

要求 **Zig 0.17.1**、Windows 10 1809+ / Windows 11。包依赖为 `jsonz`、`toml`
（`build.zig.zon` 声明，构建时自动拉取）；Win32 头文件由构建系统自带的 `addTranslateC`
在构建期翻译（`src/platform/win/win32.h` → `win32_c` 模块）。

### 编辑器（Zed）

`.zed/tasks.json` 提供六个任务（命令面板 `task: spawn` 或 `F4`）：
`zig build`、`zig build run`、`zig build test`（`--summary all`）、
`zig build (ReleaseSafe)`、`zig fmt (current file)`、`zig fmt --check`。
任务的工作目录固定为仓库根，运行前保存缓冲区；`zig build run` 独占新终端，
便于按 Ctrl-C 结束游戏进程。

`.zed/debug.json` 用 CodeLLDB 提供两个调试配置：

| 配置 | 作用 |
| --- | --- |
| `Debug EzMinecraftLauncher` | 先跑 `zig build`（默认 Debug，带 PDB），再以 `zig-out\bin\EzMinecraftLauncher.exe` 启动，可下断点、单步 |
| `Attach to EzMinecraftLauncher` | 附加到已由 `zig build run` 启动的实例，不重启进程 |

注意 `zig build (ReleaseSafe)` 会覆盖同一个可执行文件；之后调试时 `Debug`
配置会重新构建 Debug 版。CodeLLDB 在 ARM64 Windows 上无法下载，x64 正常。

### 命令行

| 参数 | 说明 |
| --- | --- |
| `--list-versions` | 列出 `versions\` 下的 26.x 版本 |
| `--print-command <版本> [用户名]` | 只解析并打印最终 java 命令行，不启动 |
| `--launch <版本> [用户名]` | 解析完成后直接拉起游戏进程并打印 pid，不等待退出 |
| `--verify <版本> [用户名]` | 校验并修复版本文件（缺失的库、客户端 jar、资源对象），不启动 |
| `--install <版本>` | 从远程目录安装版本：下载版本 JSON 并备齐全部启动文件，不启动 |
| `--list-remote` | 列出 Mojang 远程版本目录的全部条目 |
| `--install-java <组件\|版本>` | 下载 Mojang 运行时；给版本号时从版本 JSON 的 `javaVersion.component` 推组件 |
| `--diagnostics` | 导出诊断信息（系统、配置、日志尾部）到 `diagnostics.txt` |
| `--no-assets` | 跳过资源文件校验/下载 |
| `--root <目录>` | 指定游戏目录（默认 `%APPDATA%\.minecraft`） |
| `<版本> [用户名]` | 图形界面启动时预填版本与用户名 |

```powershell
.\zig-out\bin\EzMinecraftLauncher.exe --print-command 26.3 Notch
```

## 架构与分模块文档

```
src/
  main.zig            命令行解析 → GUI / print-command / verify / launch / install-java
  core/               纯 std，无 win32 UI、无渲染，可无窗口测试（root.zig 平面导出）
    base/             进程 I/O 基础设施 + 日志        → docs/core/base.md
    storage/          启动器数据：目录/配置/实例     → docs/core/storage.md
    net/              HTTP 抓取、缓存、镜像、下载调度 → docs/core/net.md
    game/             版本 JSON、远程目录、资源、natives、运行时 → docs/core/game.md
    java/             本机 Java 运行时发现           → docs/core/java.md
    auth/             离线账户                       → docs/core/auth.md
    launch/           启动计划、参数展开、进程、准备流程编排 → docs/core/launch.md
  platform/win/       win32 平台层                   → docs/win/platform.md
  ui/fluent/          Windows 控件库               → docs/ui/fluent.md
  ui/examples/        独立示例                     → docs/ui/fluent.md
  ui/winui3/          启动器页面与业务操作         → docs/ui/winui3.md
  ui/gnome/、platform/linux/   非 Windows 占位       → docs/linux/root.md
```

Windows 界面依赖方向：`app → winui → fluent → win32`。`winui` 另行导入 `core`，控件库不依赖启动器业务。
`core` 不依赖任何上层，平台相关输入（`std.Io`、环境变量）由 `main` 启动时注入
（`mcl.io.install(init.io, init.minimal.environ)`），因此核心逻辑换平台不用改。

各层的用法细节在 `docs/` 下按源码目录结构组织：

| 文档 | 内容 |
| --- | --- |
| [core/base](core/base.md) | io 注入、文件封装、跨平台扫描原语、结构化日志 |
| [core/storage](core/storage.md) | 目录布局、launcher.toml、实例存储 |
| [core/net](core/net.md) | 抓取、元数据缓存、镜像路由、校验下载、并发调度 |
| [core/game](core/game.md) | 版本解析、资源索引、本地库、Mojang 运行时 |
| [core/java](core/java.md) | release 元数据探测、有界扫描、安装去重 |
| [core/auth](core/auth.md) | 离线 UUID 与会话 |
| [core/launch](core/launch.md) | 启动计划（launch_plan）、参数展开、进程创建、pipeline |
| [ui/fluent](ui/fluent.md) | 可复用导航、页面边界、控件、动效与输入 |
| [ui/winui3](ui/winui3.md) | 启动器页面、布局与语言 |
| [win/platform](win/platform.md) | 平台层总览（win32/host/dcomp/renderer/system/mft 分文档） |
| [linux/root](linux/root.md) | 非 Windows 占位后端 |

## 页面

| 页面 | 作用 |
| --- | --- |
| 主页 | 选版本、填用户名、启动 / 取消，显示阶段、进度与环境摘要 |
| 版本 | 列出 `versions\` 下的 26.x；选中后可直接启动、校验并修复、开新实例或打开版本目录 |
| 实例 | 选择实例，编辑名称、内存、Java、资源校验与 JVM 参数；启动 / 校验 / 打开目录 / 复制 / 设为默认 / 删除 |
| 设置 | 外观（主题、语言、导航样式、交互音效）、账户、游戏（目录 / 内存 / 资源校验）、Java 运行时、日志与诊断 |
| 日志 | 启动过程与运行日志，可清空、自动滚动；文件以 UTC 记录，页面按本地时区显示 |

在[设置 → 外观](ui/shell.md)选择左侧或顶部导航、开关交互音效。F6 定位导航，方向键移动，Enter 确认，Alt+左方向键返回。

页面数据懒加载（首次进入才取）：日志环形缓冲、实例列表、Java 运行时枚举、
版本 Java 要求和 DirectWrite 字体格式。启动时只构建主页。

## Java 运行时

- **常规发现**（[docs/core/java.md](core/java.md)）：读每个安装的 `release`
  元数据判定版本，范围限定为 `MCL_JAVA` → `JAVA_HOME` → `PATH` →
  Program Files 有界扫描；不启动任何候选可执行文件。
- **NTFS MFT 深度搜索**（[docs/win/mft.md](win/mft.md)）：设置页手动触发，
  只读遍历已挂载 NTFS 卷的 MFT，内存有界（固定缓冲 + 候选上限），
  可随时停止；结果校验去重后并入运行时列表。
- **自动下载**（[docs/core/game.md](core/game.md)）：探测结果都不满足版本要求时，
  按版本 JSON 的 `javaVersion.component` 从 Mojang 元数据链下载官方运行时
  到 `<启动器数据目录>\runtimes\<组件>\`；同一逻辑即
  `--install-java` 命令行。

启动选择优先级：实例 `java_path` → 全局 `java_path` → 满足版本要求的最小运行时。

## 本地库（natives）

只有带旧式 `"natives": {…}` 映射的库才解压到 `versions/<id>/natives/`
（覆盖写、跳过重复条目）。26.x 的 `:natives-windows` 制品是普通 classpath jar，
游戏自己解压到 `natives/lwjgl` 等子目录，走完整流程时不产生我们这边的解压动作。

## 数据位置

启动器自有数据默认在 `%LOCALAPPDATA%\EzMinecraftLauncher\`；可执行文件名
包含 `portable`（不区分大小写）时改用 `<可执行文件目录>\data\`，完全随目录走。

| 内容 | 路径 |
| --- | --- |
| 配置 | `<启动器数据目录>\launcher.toml` |
| 日志 | `<启动器数据目录>\launcher.log`（轮转最多 5 个 × 2 MiB） |
| 诊断包 | 设置 → 日志与诊断 → 导出诊断包 |
| 运行时 | `<启动器数据目录>\runtimes\<组件>\` |
| 实例 | `<启动器数据目录>\instances\<id>\instance.json`，游戏目录为同级 `minecraft\` |
| 游戏数据 | 默认 `%APPDATA%\.minecraft`，实例则使用各自的 `minecraft\` |

## 资源与清单文件

`resources\` 随源码分发（i18n 由构建安装到 `zig-out\resources\i18n\`）：

| 文件 | 作用 |
| --- | --- |
| `i18n/zh_cn.json`、`i18n/en_us.json` | 全部界面与命令行文案（[docs/ui/l10n.md](ui/l10n.md)） |
| `schemas/launcher.schema.toml` / `launcher.schema.json` | launcher.toml 的模式定义与编辑器校验 |
| `schemas/i18n.schema.json` | 文案键清单的编辑器校验 |
| `schemas/updates.schema.json` | `updates.json`（更新检查清单）的结构定义 |
| `examples/launcher.toml` | launcher.toml 示例 |

`updates.json` 是启动器检查更新用的清单，发布时托管在更新源上，
结构与 `schemas/updates.schema.json` 对应：`latest`（最新版）、
`recommended`（推荐稳定版）、`history`（历史版本，键为版本号），
每个版本都是 `{version, date, desc}`。当前没有发布版，仅定义了结构，
代码尚未接入检查逻辑。

三个 JSON Schema 的 `$id` 与编辑器解析地址均指向
`https://raw.githubusercontent.com/NTS-Official/EzMinecraftLauncher/main/resources/schemas/<名字>.json`；
仓库根的 `taplo.toml` 把 `launcher.toml` 关联到 `launcher.schema.json`
（launcher.schema.toml 是 toml-schema DSL，不是 JSON Schema，Taplo 用 JSON 镜像）。

## 已知限制（后续工作）

- **Mica 背景**：由 `WS_EX_NOREDIRECTIONBITMAP` 窗口 + D3D11
  `CreateSwapChainForComposition` + DirectComposition 实现
  （[docs/win/host.md](win/host.md)）。`system.applyBackdrop` 保留 best-effort
  语义：低于 Windows 11 或 `DwmSetWindowAttribute` 失败时退回不透明渐变。
- **进程生命周期**：`pipeline.run` 在工作线程阻塞等待游戏退出（不阻塞 UI）；
  界面显示"游戏运行中"，`取消` 变 `结束游戏`（按 PID 终止）；非零退出码时
  日志提示并列出最新 crash-report。
- **版本范围**：只解析 26.x（`minecraftArguments` 旧格式不支持）。
- **登录**：仅离线模式。
- **实例管理**：可新建/复制/删除/重命名/设为默认，内存、Java、资源校验、JVM 参数
  均可在实例详情里改；尚不能导入整合包。
- **文本输入**：TextField 按 UTF-8 码点边界编辑，WM_CHAR 重组 UTF-16 代理对，
  中文可正常输入；版本号字段只收 ASCII。
- **Java 常规发现**：环境变量、PATH 与 Program Files 有界扫描；Program Files
  之外的非标准位置由 MFT 深度搜索覆盖（仅 NTFS 驱动器号卷）。
- **Java 自动下载**：只下载 Mojang 官方运行时；不检测系统包管理器，也不做版本降级。
