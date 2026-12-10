# platform/win/win32.h / win32.zig

Win32 声明的唯一入口。

- `win32.h`：构建期由 `build.zig` 的 `b.addTranslateC` 翻译成 `win32_c` 模块，
  内容：`windows.h`、`d2d1`、`d2d1_1`、`dwrite`、`d3d11`、`dxgi1_2`。
- `win32.zig`：`pub const c = @import("win32_c")`。全项目共用这一份翻译结果，
  任何需要 Win32 符号的地方 `@import` 本文件取 `c`，不各自 translate-c。

mingw 的 `dcomp.h` 无法被 translate-c 处理，也没有 `dcomp` 导入库，
所以 DirectComposition 不在本头里——见 [dcomp.md](dcomp.md) 的手工声明。

用法：

```zig
const win32 = @import("platform/win/win32.zig");
const c = win32.c;
c.CreateWindowExW(...);
```

`app.manifest`：Common Controls 6、PerMonitorV2 DPI、UTF-8 代码页；
`resource.rc` 以数字类型 24（RT_MANIFEST）嵌入，`build.zig` 用 `addRcFile`
编译进 exe。
