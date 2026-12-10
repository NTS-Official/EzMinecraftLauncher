# platform/win/hybrid_painter.zig

可选的 CPU/GDI 混合渲染器，与 `d2d.zig` 接口对齐。
选择在 `platform/win/root.zig`：`platform_options.hybrid = true` 时
渲染器类型切换到本模块。

## 渲染面

- `DibSurface`：BGRA8 预乘像素表面，所有"绘制"都是写内存，
  适合 CPU 侧批量绘制；alpha 0 保持透明，Mica 同样能透过来。
- `SurfaceSink`：表面 → 实际输出的策略（如把 DIB 画到窗口 DC）；
  `setSurfaceSink(sink)` 注入。
- `TextBackend`：文本绘制/测量后端接口（`TextDrawFn` / `TextMeasureFn`），
  `setTextBackend(backend)` 注入 DirectWrite 或其它实现——像素填充与
  文本排印解耦。

## Renderer

API 与 `d2d.Renderer` 一一对应：

```zig
var r = try hybrid_painter.Renderer.init(&composition);
r.resize(w, h);
r.setTextBackend(dwrite_backend);
r.setSurfaceSink(sink);
r.begin(background);
r.fillRound(rect, radius, color);   // 写像素
_ = r.end();
r.present();                        // 经 sink 输出
```

- 同样提供 `fillRect` / `fillRound` / `strokeRound` / 渐变 / `line` /
  `pushClip` / `rotateAround` / `text` / `measure` 等原语
  （基础类型 `Color` / `Rect` / `Transform` 与 d2d 同构，`identity` 单位变换）。
- 生命周期：`beforeResize` / `afterResize` / `hasTarget` / `deinit` 与 d2d 语义一致。
- 选择依据：渲染器是编译期二选一，UI 层不感知差异；调试渲染差异或
  避免 GPU 管线时用它。
