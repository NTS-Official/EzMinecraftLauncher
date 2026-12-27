# WSLg 窗口验证（2026-12-26）

在 WSL2 的 openSUSE Tumbleweed 上使用 WSLg 1.0.79 和 Ghostscript 10.08.1，Windows 程序互操作已关闭。

- X11 使用 `DISPLAY=:0`。[测试窗口](../linux/root.md#在-wslg-上验证窗口)经 XWayland 显示，WSLg 登记了 Ghostscript 窗口。对 480 × 180 客户区回读得到背景色 `#111e2e`、圆心颜色 `#33cc99`，文字区域有 1513 个纯白像素。发送回车后窗口关闭，进程退出码为 0。
- Wayland 使用 `WAYLAND_DISPLAY=wayland-0`。`wl_display_roundtrip` 返回 2，验证范围限于连接和响应。

本次未运行启动器或构建 Zig 程序。
