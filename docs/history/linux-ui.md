# Linux OpenGL 预览（2026-12-26）

新增独立的 KDE Plasma / Breeze 风格 OpenGL 预览程序。`src/ui/plasma/preview.frag` 使用一个片段着色器绘制背景和三层带渐变、圆角及解析式抗锯齿的图形。`--check` 模式会从隐藏 GLFW 窗口回读四个中心线像素，检查背景和三层图形是否实际进入帧缓冲。

## 构建与输入

Linux 目标跳过 Win32、Direct3D 和 HLSL 工具链。`-Dlinux-gl=true` 启用预览步骤，`run-linux-gl` 可直接从构建缓存启动。`linux-gl` 可通过 `--prefix` 安装到 Linux 文件系统。窗口在无事件时等待，启用 GLFW 的 `GLFW_STICKY_KEYS` 保留同一批事件内已按下又松开的 Escape 键。

openSUSE Tumbleweed、Zig 0.17.1、GLFW 3.5.1 下，`zig fmt --check build.zig src`、`zig build`、`zig build test` 和预览的 `debug`、`small` 构建通过。两项单元测试覆盖横向窗口和奇数宽高的纵向窗口。Windows 目标已检查构建步骤列表。

## WSLg 绘制和退出

预览使用系统 GLFW 和 Mesa，从签名校验通过的 openSUSE RPM 临时加载 Wayland 光标及 EGL 库、Xcursor、Xfixes、Xinerama 和 Xrandr。Zig 缓存和安装目录位于 Linux 文件系统。

| 场景 | 结果 |
| --- | --- |
| Wayland、XWayland 隐藏窗口 | Mesa 26.2.8、OpenGL 4.1 Core、D3D12（Intel UHD Graphics），800 × 500 四点回读通过 |
| Wayland 可见窗口 | 按标题匹配主窗口的 `xdg_toplevel`、`xdg_surface` 和 `wl_surface`，确认主表面绑定了非空 `wl_buffer` 并提交 |
| XWayland 软件渲染 | `LIBGL_ALWAYS_SOFTWARE=1`，llvmpipe、OpenGL 4.6 Core，四点回读通过 |
| XWayland 可见窗口 | 800 × 500 → 361 × 557 → 860 × 480，逐次回读背景和三层颜色均为 `#232629`、`#1868a3`、`#37a8e3`、`#5ae8cd` |
| XWayland 退出 | 分别发送 `WM_DELETE_WINDOW` 和紧邻的 Escape 按下、松开事件，窗口关闭，进程退出码均为 0 |

Wayland 下 Mesa 探测驱动时报告 `ZINK: failed to choose pdev`，最终创建了 D3D12 硬件上下文，像素检查退出码为 0。

## 空闲采样

`zig build run-linux-gl -Dlinux-gl=true -Doptimize=small` 使用 XWayland 和 Intel UHD 硬件渲染，窗口大小为 800 × 500。启动 2 秒后每秒读取一次预览进程的 `/proc/<pid>/smaps_rollup`，共 10 次。RSS 中位数为 105.01 MiB，PSS 为 81.05 MiB，私有驻留内存（`Private_Clean + Private_Dirty`）为 59.63 MiB。10 秒内 `/proc/<pid>/stat` 的用户态与内核态 CPU 计时合计增加 0 个时钟节拍，采样系统为 100 Hz。

数据仅覆盖独立预览进程，未统计桌面合成器进程或单独核算显存。

使用方式见 [`docs/linux/root.md`](../linux/root.md#构建和运行-opengl-预览)。

## 早期占位模块记录

占位阶段将 KDE Plasma 界面入口设为 [`src/ui/plasma/root.zig`](../../src/ui/plasma/root.zig)，构建导入名为 `plasma_ui`。窗口和绘制入口保留在 `src/platform/linux/root.zig`。当时两个模块仅用于验证导入关系。

### 占位阶段的 Zig 0.17.1 验证

- `zig fmt --check build.zig src` 通过。两个占位入口分别运行 `zig test` 通过，仅覆盖模块编译和空测试。
- `zig build --help -Dtarget=x86_64-windows` 能加载构建配置。
- WSL 上的 `zig build test` 与基线 `cfc3b6b` 均为 4/22 步成功，3 步失败。两次编译诊断一致，涉及 Windows 头文件、`d3dcompiler_47`、`kernel32` 和进程句柄类型。
