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
- 尺寸按 PerMonitorV2 DPI 换算；`WM_DPICHANGED` 后由 UI 层重排，启动器最小窗口为 400 × 360 DIP。启动器通过 `GWLP_USERDATA` 关联窗口和对应的 `App`，销毁前解除关联。

## Composition

```zig
var comp = try host.Composition.init(hwnd, width, height);
defer comp.deinit();
```

`comp.driver` 表示实际使用的设备。默认先用 `D3D11_CREATE_DEVICE_PREVENT_INTERNAL_THREADING_OPTIMIZATIONS`
创建硬件设备，减少驱动额外工作线程的常驻开销。创建失败时去掉该标志再试一次硬件，仍失败才回退到 WARP。
[指定 WARP 构建](renderer.md) 会跳过硬件设备。两种路径下 WARP 都保留并行光栅化。

合成交换链为双缓冲 BGRA8、预乘 alpha、`FLIP_SEQUENTIAL`。创建时将交换链绑定到
窗口的 DirectComposition 视觉树并 `Commit`，绘制时直接调用 `try comp.present()`。

调整大小时，先调用 `renderer.beforeResize(&r)` 解绑并释放旧视图，
再 `try comp.resize(width, height)` 和 `try renderer.afterResize(&r, &comp)`。
窗口最小化时暂停绘制。遇到 `error.DeviceLost`，按渲染器、合成对象的顺序释放，
用当前客户区重建；若连续失败则结束消息循环并记录错误。

空闲时，启动器用 `GetMessageW` 等待输入。存在后台任务或下一次定时刷新时，使用 `host.waitForInput(timeout_ms)` 等待消息或超时。
背景清成透明色，再由 `theme.micaOverlay()` 叠加渐变。Mica 不可用时绘制不透明背景。

## 图标

窗口类注册时从 exe 资源 `AppIcon`（`resource.rc` 的 `AppIcon ICON
"app.ico"`）加载 `hIcon`（`LoadIconW`）与 `hIconSm`（`LoadImageW`，按
`SM_CXSMICON/SM_CYSMICON` 取小图标）。任务栏、Alt+Tab 与 exe 文件图标同源。
资源名按字符串查找；HANDLE→HICON 转换处关闭运行时安全检查（句柄常为奇数）。