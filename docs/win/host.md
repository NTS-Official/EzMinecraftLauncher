# platform/win/host.zig

自持窗口与合成管线：窗口由本层创建，渲染目标是 D3D11 交换链 +
DirectComposition 视觉树，这样才能在 Mica 桌面背景上合成。

## 窗口

```zig
const win = try host.Window.create("EzMinecraftLauncher", "启动器", 1280, 800);
defer win.destroy();
win.show();
host.installWindowProc(hwnd, userdata);   // 注册 WndProc（消息分发给 ui 层）
while (host.pump()) { ... }               // 消息泵，false = 收到 WM_QUIT
win.requestRedraw();                      // InvalidateRect 封装（跨线程安全）
```

- `Window.create`：`RegisterClassExW` + `CreateWindowExW`，样式带
  `WS_EX_NOREDIRECTIONBITMAP`——没有这个标志，DWM 按不透明合成，
  `Clear(alpha 0)` 也看不到 Mica。
- 尺寸按 PerMonitorV2 DPI 换算；`WM_DPICHANGED` 后由 ui 层重排。

## Composition（合成管线的三件套）

```zig
var comp = try host.Composition.init(hwnd, width, height);
defer comp.deinit();
```

初始化路径：

```
D3D11CreateDevice(BGRA 支持)
  → QueryInterface(IDXGIDevice) → CreateDXGIFactory1
  → CreateSwapChainForComposition（合成交换链，无 HWND 绑定）
  → IDCompositionDevice.CreateTargetForHwnd / CreateVisual
  → SetContent(swapchain) → SetRoot → Commit
```

- `resize(width, height)`：重建交换链缓冲（`ResizeBuffers`），DComp 视觉不变。
- `backBufferBitmap(context)`：把后备缓冲包成
  `ID2D1Bitmap1`（`TARGET | CANNOT_DRAW`）——渲染器 `SetTarget` 画的就是它。
- `present()`：`Present(1, 0)` + DComp `Commit`。
- 尺寸上限 8192，超出打印告警并钳制（防止最小化恢复时被异常客户区尺寸
  骗去分配超大表面）。

背景清成 alpha 0，Mica 才会透过来；上面叠 86% 不透明度的渐变
（见 `system.applyBackdrop` 与 ui/theme）。
## 图标

窗口类注册时从 exe 资源 `AppIcon`（`resource.rc` 的 `AppIcon ICON
"app.ico"`）加载 `hIcon`（`LoadIconW`）与 `hIconSm`（`LoadImageW`，按
`SM_CXSMICON/SM_CYSMICON` 取小图标）。任务栏、Alt+Tab 与 exe 文件图标同源。
资源名按字符串查找；HANDLE→HICON 转换处关闭运行时安全检查（句柄常为奇数）。