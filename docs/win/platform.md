# platform/win

Win32 平台层——唯一允许接触 Win32/D3D/D2D 的地方，全部通过
`win32.zig` 里同一份构建期翻译的 C 头访问。

| 文件 | 用途 | 文档 |
| --- | --- | --- |
| win32.h / win32.zig | 构建期 translate-c 的 Win32/D2D/D3D 头 | [win32.md](win32.md) |
| host.zig | 窗口创建、消息泵、D3D11 交换链 + DirectComposition | [host.md](host.md) |
| dcomp.zig | DirectComposition 接口（手工 vtable 声明） | [dcomp.md](dcomp.md) |
| d2d.zig | Direct2D/DirectWrite 渲染器（默认） | [d2d.md](d2d.md) |
| hybrid_painter.zig | CPU/GDI 混合渲染器（可选） | [hybrid_painter.md](hybrid_painter.md) |
| system.zig | 亮暗、强调色、Mica、圆角、语言、打开目录 | [system.md](system.md) |
| mft.zig | 内存有界的只读 NTFS MFT 搜索 | [mft.md](mft.md) |

`root.zig` 按平台选项选择渲染器：`platform_options.hybrid = true` 时用
`hybrid_painter`，否则用 `d2d`。

`resource.rc` 以 RT_MANIFEST（类型 24）嵌入 `app.manifest`
（Common Controls 6 + PerMonitorV2 DPI + UTF-8 代码页）。

## 构建后端与资源

资源嵌入依赖 LLVM 后端：自托管（`-fno-llvm`）后端会静默跳过
`addWin32ResourceFile`，exe 中不会出现 `.rsrc` 节与 RT_MANIFEST，进程按
DPI 不感知运行，Windows 会对窗口做位图拉伸（界面发虚、失去 ClearType /
抗锯齿观感）。因此 `build.zig` 固定 `exe.use_llvm = true`。

修改 `app.manifest` 后需同时更新 `resource.rc` 的时间戳：resinator 不把
manifest 计入构建依赖，否则 exe 仍携带旧资源。`assemblyIdentity/@version`
必须是四段数字（如 `0.1.0.0`），三段版本会让 SxS 拒绝加载，进程以
“并行配置错误”退出。
