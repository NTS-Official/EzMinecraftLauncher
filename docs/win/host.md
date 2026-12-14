# platform/win/host.zig

自持窗口与合成管线：窗口由本层创建，渲染目标是 D3D11 交换链 +
DirectComposition 视觉树，这样才能在 Mica 桌面背景上合成。

## 窗口

```zig
const win = try host.Window.create("EzMinecraftLauncher", "启动器", 1280, 800);
defer win.destroy();
win.show();
host.installWindowProc(&windowProc);   // 注册 WndProc（消息分发给 ui 层）
while (host.pump()) { ... }               // 消息泵，false = 收到 WM_QUIT
win.requestRedraw();                      // InvalidateRect 封装（跨线程安全）
```

- `Window.create`：`RegisterClassExW` + `CreateWindowExW`，样式带
  `WS_EX_NOREDIRECTIONBITMAP`——没有这个标志，DWM 按不透明合成，
  `Clear(alpha 0)` 也看不到 Mica。
- 尺寸按 PerMonitorV2 DPI 换算；`WM_DPICHANGED` 后由 ui 层重排。

## Composition

```zig
var comp = try host.Composition.init(hwnd, width, height);
defer comp.deinit();
```

默认创建硬件 D3D11 设备，创建失败后尝试 WARP。`comp.driver` 表示当前设备。
合成交换链为双缓冲 BGRA8、预乘 alpha、`FLIP_SEQUENTIAL`。创建时将交换链绑定到
窗口的 DirectComposition 视觉树并 `Commit`，绘制时直接调用 `try comp.present()`。

调整大小时，先调用 `renderer.beforeResize(&r)` 解绑并释放旧视图，
再 `try comp.resize(width, height)` 和 `try renderer.afterResize(&r, &comp)`。
窗口最小化时暂停绘制。遇到 `error.DeviceLost`，按渲染器、合成对象的顺序释放，
用当前客户区重建；若连续失败则结束消息循环并记录错误。

`host.waitForInput(timeout_ms)` 等待消息或超时，`std.math.maxInt(u32)` 表示无限等待。
背景清成透明色，再由 `theme.micaOverlay()` 叠加渐变。Mica 不可用时绘制不透明背景。

## 图标

窗口类注册时从 exe 资源 `AppIcon`（`resource.rc` 的 `AppIcon ICON
"app.ico"`）加载 `hIcon`（`LoadIconW`）与 `hIconSm`（`LoadImageW`，按
`SM_CXSMICON/SM_CYSMICON` 取小图标）。任务栏、Alt+Tab 与 exe 文件图标同源。
资源名按字符串查找；HANDLE→HICON 转换处关闭运行时安全检查（句柄常为奇数）。