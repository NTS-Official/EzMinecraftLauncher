# platform/win

Win32 平台层——唯一允许接触 Win32/D3D11/DirectWrite 的地方，全部通过
`win32.zig` 里同一份构建期翻译的 C 头访问。

| 文件 | 用途 | 文档 |
| --- | --- | --- |
| win32.h / win32.zig | 构建期 translate-c 的 Win32/DirectWrite/D3D11 头 | [win32.md](win32.md) |
| host.zig | 窗口创建、消息泵、D3D11 交换链 + DirectComposition | [host.md](host.md) |
| dcomp.zig | DirectComposition 接口（手工 vtable 声明） | [dcomp.md](dcomp.md) |
| renderer.zig / paint_types.zig | 绘图入口、裁剪、变换、透明图层 | [renderer.md](renderer.md) |
| gpu.zig / ui.hlsl / compile_shaders.zig | 实例批次、纹理与构建期 DXBC | [renderer.md](renderer.md) |
| font_set.zig / dwrite.zig / atlas.zig | 字体集合、排版和字形图集 | [renderer.md](renderer.md) |
| sound.zig | Windows 控件音效读取与异步播放 | [sound.md](sound.md) |
| system.zig | 亮暗、强调色、Mica、圆角、语言、打开目录 | [system.md](system.md) |
| bedrock.zig | 查询当前用户的基岩版包、读取版本并激活注册的游戏 | [基岩版](../history/bedrock.md) |
| mft.zig | 内存有界的只读 NTFS MFT 搜索 | [mft.md](mft.md) |

`resource.rc` 以 RT_MANIFEST（类型 24）嵌入 `app.manifest`
（Common Controls 6 + UTF-8 代码页），并嵌入应用图标：

```rc
AppIcon ICON "app.ico"
```

`app.ico` 由 `resources/icon.png` 经 `pwsh tools/make-icon.ps1` 生成（ffmpeg
缩放 + System.Drawing 抗锯齿圆角蒙版，半径 = 边长 × 0.225 + 本脚本打包
BMP 帧，XOR 行按 GDI 约定预乘），包含 16/24/32/48/64/128/256 七档
32bpp BMP 帧。同一脚本的 64px 圆角直通 alpha 原始帧写入
`src/ui/winui3/assets/app_logo_64.bgra`（标题栏 logo 块，`@embedFile`）。资源名用字符串（`AppIcon`）：数字资源 id 要以
MAKEINTRESOURCE 整数指针传给 `LoadIconW`，奇数 id 不满足 Zig
`[*c]const c_ushort` 的对齐要求。`host.Window` 注册窗口类时以该名字
`LoadIconW`/`LoadImageW` 填充 `hIcon`/`hIconSm`，任务栏/Alt+Tab/exe 图标
同一来源；把 HANDLE 转回 HICON 的句柄值常为奇数，需在该处关闭运行时安全
检查（`host.zig` 内有注释）。

## 构建后端与资源

资源嵌入依赖 LLVM 后端：自托管（`-fno-llvm`）后端会静默跳过
`addWin32ResourceFile`，exe 中不会出现 `.rsrc` 节与 RT_MANIFEST，进程按
DPI 不感知运行，Windows 会对窗口做位图拉伸（界面发虚、失去 ClearType /
抗锯齿观感）。因此 `build.zig` 固定 `exe.use_llvm = true`。

修改 `app.manifest` 后需同时更新 `resource.rc` 的时间戳：resinator 不把
manifest 计入构建依赖，否则 exe 仍携带旧资源。`assemblyIdentity/@version`
必须是四段数字（如 `0.1.0.0`），三段版本会让 SxS 拒绝加载，进程以
“并行配置错误”退出。
### DPI 感知

manifest 不声明 DPI 感知。进程以不感知状态启动，UI 启动时（首窗口/HDC 创建
之前）由 `system.setProcessDpiAwareness(aware)` 按配置应用上下文：
`true` → `SetProcessDpiAwarenessContext(PER_MONITOR_AWARE_V2)`（老系统回退
`SetProcessDpiAwareness(PROCESS_PER_MONITOR_DPI_AWARE)`），`false` → 保持
不感知（DWM 位图拉伸整个窗口）。上下文每进程只能设一次，故调用点唯一
（`shell.initApp` 读取 `settings.dpi_awareness` 后立即应用）。调用点之前的
代码不得创建窗口、HDC 或调用依赖 DPI 的度量。
