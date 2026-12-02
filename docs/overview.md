# EzMinecraftLauncher

一个用 **Zig + Win32 + D3D11 + Direct2D** 手写的 Minecraft 启动器（离线模式）。窗口创建、
消息循环、D3D11 合成交换链与 DirectComposition 全部由平台的 `host` 层自己持有，
界面由 Direct2D / DirectWrite 绘制，视觉参照 **WinUI 3 / Fluent Design**，背景是真正的 DWM Mica。

当前范围：离线认证、26.x 版本解析与启动、实例（隔离存档目录、独立内存/JVM 参数/Java 路径）、
Java 运行时枚举与手动选择、设置持久化、结构化日志与诊断导出。

## 构建与运行

```powershell
zig build                 # 生成 zig-out\bin\EzMinecraftLauncher.exe
zig build run             # 直接运行
zig build test            # 核心 68 个 + UI 23 个单元测试，无需窗口
```

要求 **Zig 0.17.1**、Windows 10 1809+ / Windows 11。**没有任何第三方依赖**：`build.zig.zon`
的 `dependencies` 是空的，Win32 头文件由构建系统自带的 `addTranslateC` 在构建期翻译
（`src/platform/win/win32.h` → `win32_c` 模块）。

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
  core/               纯 std，无 win32、无渲染，可无窗口测试
    io.zig            平台注入的 std.Io + 环境变量读取 + Mutex 适配
    io_fs.zig         阻塞式跨平台文件封装（std.Io.Dir / std.Io.File）
    paths.zig         .minecraft 目录布局
    version.zig       版本 JSON：libraries / rules / arguments / assetIndex / javaVersion
    auth.zig          离线 UUID（MD5("OfflinePlayer:"+name) 与版本位修正）
    args.zig          参数展开、规则与 feature 过滤
    assets.zig        asset index → objects 映射
    download.zig      流式 SHA-1 校验下载（.part + 原子 rename，不整块进内存）
    natives.zig       本地库解压（仅旧版 `natives` 映射需要；覆盖写，跳过重复条目）
    java.zig          Java 运行时探测与扫描（MCL_JAVA → JAVA_HOME → PATH → 常见安装路径）
    http.zig          HTTP 抓取与带 SHA-1 校验的原子下载
    runtime.zig       Mojang 运行时元数据解析与解包安装
    launch.zig        子进程创建
    pipeline.zig      准备阶段编排：检查 → 下载 → 校验资源 → 解压（仅旧版）→ 启动（-Xms/-Xmx 与额外 JVM 参数在此注入）
    config.zig        config.json 读写（原子写、未知字段容忍、内存钳制）
    instances.zig     实例存储：instances\<id>\instance.json + 隔离的 minecraft\ 目录
    logging.zig       结构化日志、文件轮转、监听器、诊断导出
  platform/win/       win32 平台层（唯一允许接触 Win32 的地方）
    win32.h           构建期翻译的 C 头：windows.h / d2d1 / d2d1_1 / dwrite / d3d11 / dxgi1_2
    win32.zig         pub const c = @import("win32_c")，全项目共用同一份翻译结果
    host.zig          自持窗口（RegisterClassExW / CreateWindowExW + WS_EX_NOREDIRECTIONBITMAP）、
                      消息泵、D3D11 设备与 CreateSwapChainForComposition、DirectComposition 视觉树
    dcomp.zig         DirectComposition 接口（mingw 的 dcomp.h 无法翻译，这里手工声明 vtable
                      并运行时 LoadLibraryW("dcomp.dll") + GetProcAddress）
    d2d.zig           Direct2D + DirectWrite 渲染器，目标为交换链后备缓冲的 ID2D1DeviceContext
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
`core` 里没有任何 `win32` / 渲染导入，平台相关的东西（`std.Io`、环境变量）都是 `main` 在启动时
注入的（`mcl.io.install(init.io, init.minimal.environ)`），所以核心逻辑换平台不用改。

自绘界面：WinUI 3 没有可选的无依赖绑定，而手绘才能做出圆角、强调色描边、焦点环与 Fluent 图标，
也让整个程序保持零第三方依赖。

### 平台层与真正的 Mica

`ID2D1HwndRenderTarget` 画不出 Mica：带重定向表面的窗口由 DWM 按不透明合成，即使 `Clear(alpha 0)`
也看不到桌面背景。所以窗口现在由 `platform/win/host.zig` 自己创建，样式带
`WS_EX_NOREDIRECTIONBITMAP`，渲染路径是：

```
D3D11CreateDevice(BGRA) → QueryInterface(IDXGIDevice) → CreateDXGIFactory1 → IDXGIFactory2
  → CreateSwapChainForComposition → IDCompositionDevice.CreateTargetForHwnd / CreateVisual
  → SetContent(swapchain) → SetRoot → Commit
绘制：ID2D1Factory1.CreateDevice(dxgiDevice) → ID2D1Device.CreateDeviceContext
  → CreateBitmapFromDxgiSurface(后备缓冲, TARGET|CANNOT_DRAW) → SetTarget → 画 → Present + Commit
```

背景清成透明（`Clear` 用 alpha 0），DWM 的 Mica 才会透过来；渐变层用 ~86% 的不透明度叠在上面，
因为 WinUI 的 Mica 本身是高度去饱和的壁纸采样，全强度透过来会把文字对比度冲掉。

mingw 的 `dcomp.h` 无法被 translate-c 处理（`must use 'struct' tag` 一片），mingw 也没有
`dcomp` 的导入库，所以 `dcomp.zig` 手工声明了 `IDCompositionDevice` / `IDCompositionTarget` /
`IDCompositionVisual` 的 vtable 前缀，并运行时从 `dcomp.dll` 取 `DCompositionCreateDevice`。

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

实测（Debug，150% DPI，窗口 1522×1076，停在主页）：工作集 84.4 MiB、私有内存 128.9 MiB、
385 句柄 / 8 线程。这部分几乎全是 D3D11 设备、合成交换链与 DirectWrite 的字体缓存，本工程自己的
页面数据即使全部加载也只有百 KiB 量级。

渲染目标在创建时就按最终窗口尺寸建立（`resizeToDesignSize` 挪到 `Renderer.init` 之前），
否则首帧会先建一个 978×624 的后备缓冲、窗口变大后还要再重建。另外给尺寸加了 8192 上限并打印
告警，防止从最小化恢复时被异常客户区尺寸骗去分配超大表面。

**最小化开销已消失**：换上合成交换链之后，最小化再恢复只让工作集从 84.4 → 85.1 MiB，不再出现
旧版 `ID2D1HwndRenderTarget` 那次 +68 MiB 且永不回收的跳变——重定向表面不再是我们的问题了。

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

- **Mica 背景**：已用 `WS_EX_NOREDIRECTIONBITMAP` 窗口 + D3D11 `CreateSwapChainForComposition` +
  DirectComposition 实现（见「平台层与真正的 Mica」）。`system.applyBackdrop` 仍然保留 best-effort
  语义：系统低于 Windows 11 或 `DwmSetWindowAttribute` 失败时退回不透明渐变，界面不会因此报错。
- **进程生命周期**：`pipeline.run` 在工作线程里阻塞等待游戏退出（不阻塞 UI）。启动后界面进入
  `游戏运行中`，`取消` 变成 `结束游戏`，按 PID 调用 `TerminateProcess` 终止；游戏退出后状态回到
  `已启动`。游戏退出后 progress.exit_code 记录退出码：非零时日志会提示，并列出 crash-reports 里最新的一份报告。
- **版本范围**：只解析 26.x（`minecraftArguments` 旧格式不支持）。
- **登录**：仅离线模式，没有微软账号登录。
- **实例管理**：可新建/删除/设为默认/重命名/复制（详情卡标题即名称输入框），内存、Java、资源校验、
  JVM 参数均可在实例详情里直接改（JVM 参数留空即沿用设置页的全局值）；尚不能导入整合包。
- **文本输入**：TextField 按 UTF-8 边界编辑，WM_CHAR 会重组 UTF-16 代理对，因此中文可以正常输入；
  版本号字段仍然只收 ASCII。
- **Java 自动下载**：只下载 Mojang 官方运行时；不检测系统包管理器，也不做版本降级。
