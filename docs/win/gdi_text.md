# platform/win/gdi_text.zig

`hybrid_painter` 的 `TextBackend` 实现：GDI 排印 + CPU 逐像素混合。

## 结构

`Backend` 持有蒙版 DIB（top-down 32bpp，`biHeight` 取负）与测量用
内存 DC，以及字体缓存（最多 24 项，键为 尺寸+粗细+族；族按
`Family` 选 Segoe UI Variable Text/Display、Cascadia Mono、
Segoe Fluent Icons）。UTF-16 缓冲固定 2048 码元，截断过长输入。

## 绘制流程

`draw(context, surface, text, rect, opts, transform, clip)`：

1. 求交：变换后矩形 ∩ `clip`（设备空间）∩ 画布边界。
2. `SaveDC` / `SetGraphicsMode(GM_ADVANCED)` + `SetWorldTransform`
   把 GDI 世界变换对齐到渲染器变换，`SetBkMode(TRANSPARENT)`，
   文字色取白，`DrawTextW` 以 `DT_NOPREFIX` 绘入蒙版（无 `clip`
   时 `DT_NOCLIP`；有 `\n` 或显式高度时 `DT_WORDBREAK`，单行垂直
   居中用 `DT_SINGLELINE|DT_VCENTER`）。
3. 逐像素回读蒙版红通道作为 coverage（0..255），经
   `blendCoverage(dst, color, coverage)` 以预乘 over 混回画布。

## 测量

`measure` 用测量 DC `GetTextExtentPoint32W` 取每行 `cx` 最大值；
测量 DC 惰性创建，不绑定位图。

## 约束

- 蒙版 DIB 尺寸变化时先清空重建（`ensureMask` / `releaseMask`）。
- 变换仅支持缩放/平移/旋转（与 `hybrid_painter.Transform` 同构，
  `toGdiTransform` 转换 `XFORM`）。
- `deinit` 释放 DC、DIB 与字体缓存，由 `shell` 资源释放点调用。
