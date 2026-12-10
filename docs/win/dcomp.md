# platform/win/dcomp.zig

DirectComposition 接口的手工声明层。

mingw 的 `dcomp.h` 无法被 translate-c 处理，mingw 也没有 `dcomp` 的导入库，
所以这里手工声明了所需的 COM 接口前缀（vtable 指针数组）并在运行时加载：

```zig
var comp = try dcomp.Device.createDevice(dxgi_device);
defer comp.deinit();
const target = try comp.createTargetForHwnd(hwnd, true);
const visual = try comp.createVisual();
visual.setContent(swapchain);
comp.setRoot(visual);
comp.commit();
```

- 接口：`Device`（`IDCompositionDevice`）、`Target`（`IDCompositionTarget`）、
  `Visual`（`IDCompositionVisual`）——只声明用到的成员函数，
  vtable 布局按 Windows SDK 头顺序。
- 加载：`LoadLibraryW("dcomp.dll")` + `GetProcAddress("DCompositionCreateDevice")`；
  不可用时返回错误（旧系统回退路径由调用侧决定）。
- 仅 `host.zig` 使用；非 Windows 平台不引用。

引用计数遵循 COM 约定：`Release` 在各 `deinit` 内成对出现。
