# 混合渲染器（hybrid）

## 2026-12-11 补齐文本、上传通道与图像绘制

`-Dhybrid=true` 混合渲染器此前只画几何（形状/渐变/轮廓），文本、图像与
上屏通道缺失。本轮补齐并修复一个不可见 bug。

- **文本后端** `src/platform/win/gdi_text.zig`（新）：`TextBackend` 的
  GDI 实现。`DrawTextW` 把文字画进蒙版 DIB（`SetWorldTransform` 对齐
  渲染器变换、`DT_NOPREFIX`/对齐/换行/`DT_VCENTER`），逐像素回读蒙版
  红通道当 coverage，按 `opts.color` 预乘 over 混回 CPU 画布；`measure`
  用 `GetTextExtentPoint32W` 取最长行。字体缓存 24 项（尺寸+粗细+族），
  族选 Segoe UI Variable Text/Display、Cascadia Mono、Segoe Fluent
  Icons。`hybrid_painter.TextDrawFn` 增加 `clip` 形参，`text()` 传入
  `currentClip()`。
- **上传通道** `host.zig` `Composition.blitSurface`：CPU 画布进交换链。
  缓存一块 `USAGE_STAGING` 纹理（尺寸变化时重建），`Map(WRITE)` 后按
  `RowPitch` 逐行 memcpy，`Unmap` 再 `CopyResource` 到后台缓冲。
  `shell.zig` 用 `comptime @hasDecl` 安装 `setTextBackend` /
  `setSurfaceSink`，`present()` 按 `r.present` 是否存在分流。
- **图像绘制修复** `hybrid_painter.sampleImageBilinear`：通道循环
  `while (shift < 24)` 只覆盖 B/G/R 三个字节，alpha 恒 0，混合结果
  全透明 → `drawImageRound` 画不出任何东西（标题栏 logo 块不可见）。
  改为 `shift < 32` 四通道，并把直通 alpha 采样结果预乘后再交给
  `blendPremultiplied`（半透明源不再发亮）。
- 排查方法：同一 tile 先 `fillRound` 纯色再 `drawImageRound`——纯色
  可见而图像不可见，把问题锁定在采样管线而非几何/裁剪。
- 验证：D2D / hybrid 构建、`zig build test` 退出 0；hybrid 运行截图
  确认完整 UI（导航/卡片/文本/标题栏 logo）。

## 2026-12-11 修复通道循环整数溢出

`sampleImageBilinear` 把循环计数从 `shift < 24` 放宽到 `shift < 32`
覆盖四个通道时，计数器仍是 `u5`（最大 31），第四次迭代结束时
`shift += 8` 溢出 → 运行时 panic（进程退出码 3，栈顶
`hybrid_painter.zig:727`）。计数器改为 `u6`，移位量
`@as(u5, @intCast(shift))`；新增单测：1×1 直通 alpha (200,128) 采样
应得预乘 (100,128)。注：改完 24→32 时先做的验证截图截到了前台其它
窗口（像素采样命中错误目标），误以为正常——教训：渲染验证必须
`PrintWindow` 按窗口句柄截取本进程窗口。
