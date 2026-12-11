# PROCESS

当前要求的实施进度。历史进度见 `docs/history/`。

## 2026-12-11 应用图标产物统一圆角

`tools/make-icon.ps1` 增加圆角蒙版步骤（ffmpeg 缩放 → System.Drawing
抗锯齿圆角，半径 = 边长 × 0.225），`app.ico` 七档帧重生成（XOR 行按 GDI
预乘约定打包），64px 直通 alpha 帧写入
`src/ui/winui3/assets/app_logo_64.bgra`（标题栏 logo 块）。验证：构建
两模式 + 测试退出 0；`Icon.ToBitmap` 与 `ExtractIcon(exe)` 提取均为
圆角渲染。详见 `docs/history/win-icon-dpi.md`。

随圆角资产首次进入 4 通道采样路径，暴露上一轮 `sampleImageBilinear`
计数器 `u5` 在 `shift < 32` 下的溢出 panic（退出码 3）：计数器改 `u6`、
移位量 `@intCast`，补 1×1 四通道预乘单测。`PrintWindow` 按窗口句柄
验证 hybrid 窗口标题栏圆角 logo 与激活后稳定性。详见
`docs/history/hybrid-renderer.md`。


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
