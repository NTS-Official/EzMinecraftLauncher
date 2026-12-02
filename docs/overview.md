# EzMinecraftLauncher

一个用 **Zig + Win32 + Direct2D** 手写的 Minecraft 启动器（离线模式）。窗口与消息循环交给
[capy](https://github.com/capy-ui/capy)，界面全部由我们自己用 Direct2D / DirectWrite 绘制，
视觉参照 **WinUI 3 / Fluent Design**。

当前范围：离线认证、26.x 版本解析与启动、实例（隔离存档目录、独立内存/JVM 参数/Java 路径）、
Java 运行时枚举与手动选择、设置持久化、结构化日志与诊断导出。

## 构建与运行

```powershell
zig build                 # 生成 zig-out\bin\EzMinecraftLauncher.exe
zig build run             # 直接运行
zig build test            # 核心 65 个 + UI 23 个单元测试，无需窗口
```

要求 Zig 0.14.1、Windows 10/11。依赖（capy）由 `build.zig.zon` 固定到指定 commit。

### 命令行

| 参数 | 说明 |
| --- | --- |
| `--list-versions` | 列出 `versions\` 下的 26.x 版本 |
| `--print-command <版本> [用户名]` | 只解析并打印最终 java 命令行，不启动 |
| `--verify <版本> [用户名]` | 校验并修复版本文件（缺失的库、客户端 jar、资源对象），不启动 |
| `--install-java <版本\|组件>` | 下载对应版本要求的 Mojang Java 运行时 |
| `--diagnostics` | 导出诊断信息（系统、配置、日志尾部）到 `diagnostics.txt` |
| `--no-assets` | 跳过资源文件校验/下载 |
| `--root <目录>` | 指定游戏目录（默认 `%APPDATA%\.minecraft`） |
| `<版本> [用户名]` | 图形界面启动时预填版本与用户名 |

```powershell
.\zig-out\bin\EzMinecraftLauncher.exe --print-command 26.3 Notch
```

## 架构

```
src/
  main.zig            命令行解析 → GUI / print-command / list-versions
  core/               纯 std，无 capy、无 win32，可无窗口测试
    paths.zig         .minecraft 目录布局
    version.zig       版本 JSON：libraries / rules / arguments / assetIndex / javaVersion
    auth.zig          离线 UUID（MD5("OfflinePlayer:"+name) 与版本位修正）
    args.zig          参数展开、规则与 feature 过滤
    assets.zig        asset index → objects 映射
    download.zig      SHA-1 校验下载（.part + 原子 rename）
    natives.zig       本地库解压（仅旧版 `natives` 映射需要；覆盖写，跳过重复条目）
    java.zig          Java 运行时探测与扫描（MCL_JAVA → JAVA_HOME → PATH → 常见安装路径）
    http.zig          HTTP 抓取与带 SHA-1 校验的原子下载
    runtime.zig       Mojang 运行时元数据解析与解包安装
    launch.zig        子进程创建
    pipeline.zig      准备阶段编排：检查 → 下载 → 校验资源 → 解压（仅旧版）→ 启动（-Xms/-Xmx 与额外 JVM 参数在此注入）
    config.zig        config.json 读写（原子写、未知字段容忍、内存钳制）
    instances.zig     实例存储：instances\<id>\instance.json + 隔离的 minecraft\ 目录
    logging.zig       结构化日志、文件轮转、监听器、诊断导出
  platform/win/       win32 平台层
    win32.zig         全项目唯一的 @cImport（windows.h / d2d1 / dwrite / d3d11 / dxgi1_2）
    d2d.zig           Direct2D + DirectWrite 渲染器（矩形、圆角、描边、渐变、裁剪、文本、测量）
    system.zig        亮暗主题、系统强调色、Mica/圆角/深色标题栏、用 ShellExecuteW 打开目录（best-effort）
    app.manifest      Common Controls 6 + PerMonitorV2 DPI + UTF-8
    resource.rc       以数字类型 24 (RT_MANIFEST) 嵌入上面的 manifest
  ui/                 界面层
    tokens.zig        WinUI 3 设计令牌：颜色、字体、字号、圆角、间距、动效
    theme.zig         运行时主题（跟随系统 / 浅色 / 深色 + 系统强调色）
    widgets.zig       控件视觉：按钮、文本框、导航项、开关、进度条、卡片、滚动条、左右省略号
    shell.zig         NavigationView 外壳与五个页面（主页 / 版本 / 实例 / 设置 / 日志）
    text_field.zig   单行文本编辑缓冲区（UTF-8 边界、代理对、容量钳制），纯 std 可直接单测
    logfmt.zig       日志时间戳解析（UTC → 本地时钟），纯 std 可直接单测
```

依赖方向是单向的：`app → ui → platform`，`ui → core`，`platform → core`，`core` 不依赖任何上层。

自绘而不是用 capy 控件的原因：capy 0.4.1 的 win32 绘制上下文是空实现（`rectangle()` / `text()`
直接丢弃参数），Dropdown / CheckBox 在 vendored zigwin32 下无法编译；同时手绘才能做出 WinUI 的
圆角、强调色描边、焦点环与 Fluent 图标。

## 页面

| 页面 | 作用 |
| --- | --- |
| 主页 | 选实例、填用户名、启动 / 取消，显示阶段、进度与环境摘要 |
| 版本 | 列出 `versions\` 下的 26.x；选中后可直接启动、校验并修复、开新实例或打开版本目录 |
| 实例 | 左侧实例列表，右侧编辑名称、内存、Java、资源校验与 JVM 参数；启动 / 校验 / 打开目录 / 复制 / 设为默认 / 删除 |
| 设置 | 外观（主题 + 强调色）、账户、游戏（目录 / 内存 / 资源校验）、Java 运行时、日志与诊断 |
| 日志 | 启动过程与运行日志，可清空、自动滚动；文件以 UTC 记录，页面按本地时区显示 |

### 懒加载与空载开销

只有主页在启动时构建；其余页面的数据都是第一次打开该页面时才取：

| 资源 | 何时加载 | 说明 |
| --- | --- | --- |
| 日志环形缓冲（400 行 × 256 B ≈ 100 KiB） | 首次进入「日志」页 | 首次分配时从 `launcher.log` 末尾读 64 KiB 回填，晚打开也能看到启动日志；在打开之前，`logging` 的监听器直接丢弃记录（文件里仍然有） |
| 实例列表（每个实例一个 `instance.json`） | 首次进入「实例」页、启动、新建/复制/删除 | `saveConfig()` 在列表未加载时不写 `selected_instance`，避免用空值覆盖配置 |
| Java 运行时枚举（每个 JDK 跑一次 `java -version`） | 首次进入「设置」页、`重新检测`、下载完成后 | 启动时只对最佳候选做一次探测（`detectJava()`），不再枚举整台机器 |
| 需要的 Java 主版本（读 + 解析 ~200 KiB 版本 JSON） | 首次用到时缓存 | 以版本号字符串为键；paint 路径每帧都会问，之前每帧解析一次 |
| DirectWrite 字体格式 | 首次绘制用到某个字号时 | `Renderer.formatFor` 按 (字号, 粗细, 字族) 缓存，最多 12 个 |

实测（Debug，150% DPI，窗口 1500×1020 客户区，停在主页）：空载工作集 58.9 MiB、私有内存
47.7 MiB、10 秒空闲 CPU 16 ms、319 句柄 / 4 线程。这部分几乎全是 Direct2D 的 HWND 渲染目标
隐含创建的 D3D11 设备与驱动分配，本工程自己的页面数据即使全部加载也只有百 KiB 量级；
ReleaseFast 实测无明显差异（58.2 / 48 MiB），所以没有为了省内存去改默认构建模式。

渲染目标在创建时就按最终窗口尺寸建立（`resizeToDesignSize` 挪到 `Renderer.init` 之前），
否则首帧会先建一个 978×624 的目标、窗口变大后 D2D 只能重建交换链。另外给目标尺寸加了
8192 上限并打印告警，防止从最小化恢复时被异常客户区尺寸骗去分配超大表面。

**已知开销**：窗口最小化再恢复时，DWM 会重建重定向表面，D2D 的 HWND 渲染目标随之重新绑定，
私有内存在这个瞬间会 +68 MiB 并保持（此后多次最小化/恢复不再增长）。把这次的改动 stash
掉用纯旧代码复现，同样 +68 MiB，所以这是 `ID2D1HwndRenderTarget` 固有的行为，不是懒加载引入的；
真正的解法是改用 D3D11 合成交换链（见「已知限制」里的 Mica 部分）。

## Java 运行时

`core/java.zig` 会枚举 `MCL_JAVA`、`JAVA_HOME`、`PATH` 以及 `C:\Program Files` 下的常见安装
（Adoptium / GraalVM / Zulu / Microsoft / BellSoft），逐个跑 `-version` 解析出主版本号，并按目录
去重（一个 JDK 同时有 `java.exe` 与 `javaw.exe`）。设置页的 `‹ n/m ›` 用来在检测结果里切换，
选择写进 `config.json` 的 `java_path`，下次启动沿用它；`重新检测` 重新扫描。

选择优先级：实例自带的 `java_path` → 全局 `java_path` → 符合版本 `javaVersion.majorVersion`
的最小可用运行时。界面上如果所选版本低于要求，会直接写出来（例："Java 8（低于 26.3 需要的 25）"）。

### 自动下载运行时

当探测到的运行时都不满足版本要求时，设置页的 Java 卡片会把 `‹ n/m ›` 换成 `下载 Java <主版本>`。
下载走 Mojang 自己的元数据链，和 Prism 用的是同一套：

1. `https://launchermeta.mojang.com/v1/products/java-runtime/<sha>/all.json` 拿到平台 → 组件 →
   manifest 的索引；
2. 版本 JSON 的 `javaVersion.component` 决定组件（26.3 是 `java-runtime-epsilon`），
   `windows-x64` 下解析出 `piston-meta` 上的 manifest；
3. manifest 里每个文件带 `downloads.raw.{url, sha1, size}`，逐个下载到
   `%APPDATA%\EzMinecraftLauncher\runtimes\<组件>\`，按 `<dest>.part` + SHA-1 校验 + 原子改名落盘。

同一套逻辑也暴露成命令行：`EzMinecraftLauncher --install-java 26.3`（或直接给组件名
`java-runtime-epsilon`）。实测 411 个文件、101.2 MiB、约 4 分半，装完 `bin\java.exe -version`
输出 `openjdk 25.0.5.1`。下载在后台线程进行，进度显示在 Java 卡片的第二行，完成后自动写进
`config.json` 的 `java_path` 并切换过去。

## 本地库（natives）

只有带旧式 `"natives": { "windows": "natives-windows" }` 映射的库才会被解压到
`versions/<id>/natives/`，这与 Prism 的 `ExtractNatives` 一致（它只处理 `Library::isNative()`
为真的库）。26.x 没有这种映射：它的 `:natives-windows` 制品是普通 classpath jar，游戏自己按
`-Djava.library.path`、`-Djna.tmpdir`、`-Dorg.lwjgl.system.SharedLibraryExtractPath` 把 DLL 解到
`natives/lwjgl`、`natives/jna` 等子目录。因此 26.x 走完整流程时不会在我们这边产生任何解压动作。

## 数据位置

| 内容 | 路径 |
| --- | --- |
| 配置 | `%APPDATA%\EzMinecraftLauncher\config.json` |
| 日志 | `%APPDATA%\EzMinecraftLauncher\launcher.log`（轮转 `launcher.1.log` … 最多 5 个，每个 2 MiB） |
| 诊断包 | 设置 → 日志与诊断 → 导出诊断包 |
| 实例 | `%APPDATA%\EzMinecraftLauncher\instances\<id>\instance.json`，游戏目录为同级 `minecraft\` |
| 游戏数据 | 默认 `%APPDATA%\.minecraft`，实例则使用各自的 `minecraft\` |

## 已知限制（后续工作）

- **Mica 背景**：DWM 的 `DWMSBT_MAINWINDOW` 无法透过 `ID2D1HwndRenderTarget` 显示 —— 带重定向表面的
  窗口由 DWM 按不透明合成，即使 `Clear(alpha 0)` 也看不到桌面背景（[Direct2D 透明清除的既有结论](https://stackoverflow.com/questions/2603276/how-do-i-clear-a-direct2d-render-target-to-fully-transparent)、
  [`DWMWA_SYSTEMBACKDROP_TYPE` 文档](https://learn.microsoft.com/en-us/windows/win32/api/dwmapi/ne-dwmapi-dwm_systembackdrop_type)）。
  当前用垂直渐变模拟 Mica。真正的 Mica 需要 `WS_EX_NOREDIRECTIONBITMAP` 窗口 + D3D11
  `CreateSwapChainForComposition`（或 `IDCompositionSurface`）+ 预乘 alpha 的 D2D 表面，
  代价是窗口创建与消息循环要由我们自己持有，不能再借 capy 的窗口；mingw 的 `dcomp.h` 目前也无法
  翻译，需手工声明 COM 接口或运行时 `GetProcAddress`（[DirectComposition 与 Direct2D 的官方建议](https://learn.microsoft.com/en-us/windows/win32/directcomp/directcomposition-portal)）。
- **进程生命周期**：`pipeline.run` 在工作线程里阻塞等待游戏退出（不阻塞 UI）。启动后界面进入
  `游戏运行中`，`取消` 变成 `结束游戏`，按 PID 调用 `TerminateProcess` 终止；游戏退出后状态回到
  `已启动`。游戏退出后 progress.exit_code 记录退出码：非零时日志会提示，并列出 crash-reports 里最新的一份报告。
- **版本范围**：只解析 26.x（`minecraftArguments` 旧格式不支持）。
- **登录**：仅离线模式，没有微软账号登录。
- **实例管理**：可新建/删除/设为默认/重命名（详情卡标题即名称输入框），内存、Java、资源校验、
  JVM 参数均可在实例详情里直接改（JVM 参数留空即沿用设置页的全局值）；尚不能复制实例或导入整合包。
- **文本输入**：TextField 按 UTF-8 边界编辑，WM_CHAR 会重组 UTF-16 代理对，因此中文可以正常输入；
  版本号字段仍然只收 ASCII。
- **Java 自动下载**：只下载 Mojang 官方运行时；不检测系统包管理器，也不做版本降级。
