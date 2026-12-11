# PROCESS

当前要求的实施进度。历史进度见 `docs/history/`。

## 2026-12-11 混合渲染器文本后端与图像绘制修复

目标：`-Dhybrid=true` 混合渲染器从"只有几何/无文本/无上传"补齐为完整 UI：
GDI 文本后端、CPU 画布 → 合成器的上传通道、以及 `drawImageRound` 图像绘制。

- 新增 `src/platform/win/gdi_text.zig`：GDI 文本后端（DTT 绘制到蒙版 DIB、
  逐像素 coverage 混合回 CPU 画布，支持变换/裁剪/换行/对齐/测量，字体缓存）。
- `src/platform/win/hybrid_painter.zig`：`TextDrawFn` 增加 `clip` 形参；
  `text()` 传入 `currentClip()`。
- `src/platform/win/host.zig`：`Composition.blitSurface`——staging 纹理
  `Map(WRITE)` 按 RowPitch 逐行拷贝后 `CopyResource` 进后台缓冲。
- `src/ui/winui3/shell.zig`：安装文本后端与 surface sink
  （`comptime @hasDecl` 分支），`present()` 按 `r.present` 有无分流。
- 修复 `sampleImageBilinear`：通道循环 `shift < 24` 只覆盖 B/G/R，alpha
  恒为 0 → 图像整体透明不可见；改为 `shift < 32` 四通道，并按直通 alpha
  预乘后再混合。
- 验证：D2D / hybrid 构建、`zig build test` 均退出 0；hybrid 运行截图确认
  完整 UI（导航/卡片/文本/标题栏 logo 块）。
