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
