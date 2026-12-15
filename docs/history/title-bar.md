# Windows 标题栏（2026-12-15）

## 返回导航

`src/ui/winui3/shell.zig` 统一处理侧栏、顶部导航、“更多”和页内快捷入口。切换到其他页面时记住离开的页面，最多保留最近 64 项。点当前页不改记录，返回时只取出一项。历史为空时，标题栏布局移除返回键和点击区域，菜单或应用图标自动左移。

## 顶边绘制

`src/ui/fluent/title_bar.zig` 在最大化时跳过顶边。普通窗口沿用主题分隔线的透明度，失去焦点时再降低亮度。窗口客户区、缩放和拖动区域不变。

## 验证

Zig 0.17.1：`zig build --summary all` 通过 12/12 步。`zig build test --cache-dir .zig-cache/titlebar-check -j4 --summary all` 使用独立缓存，298/298 项通过。`surface_test.zig` 在 WARP 上回读深浅主题标题栏前两行像素，检查最大化和还原时的透明度。

144 DPI 的 D3D11 硬件窗口通过 Win32 消息检查“启动 → 管理 → 设置 → 再点设置 → 返回两次”和 Alt+←，历史耗尽后返回键不再接收点击。
