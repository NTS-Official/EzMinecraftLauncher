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
  `setTextBackend(backend)` 注入；本仓库的实现是 `gdi_text.zig`——
  DrawTextW 画进蒙版 DIB，逐像素把蒙版 coverage 按 `opts.color` 混回
  CPU 画布，支持变换、裁剪、对齐、换行与测量（见
  [gdi_text.md](gdi_text.md)）。
- `SurfaceSink`：表面 → 实际输出的策略；本仓库的实现是
  `host.Composition.blitSurface`——staging 纹理 `Map(WRITE)` 按
  `RowPitch` 逐行拷贝后 `CopyResource` 进交换链后台缓冲。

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
  `pushClip` / `pushOpacity` / `fillContours` / `rotateAround` / `text` / `measure`
  等原语（基础类型 `Color` / `Rect` / `Point` / `Transform` 与 d2d 同构，
  `identity` 单位变换）。

## 图层不透明度与路径填充

- `pushOpacity(alpha)` / `popOpacity()`：先把当前预乘表面快照进一块按需分配的
  缓冲（最多 2 层嵌套），`popOpacity` 时按
  `(bg*(1-alpha) + fg*alpha + 127) / 255` 逐字节混回，效果与 D2D 的
  `ID2D1Layer` 一致，供页面切换淡出、飞出层淡入使用。
- `fillContours(contours, color)`：把轮廓点变换到裁剪空间后逐扫描线求交
  （奇数交叉区间填充），偶奇规则与 D2D 的 `FillGeometry` 相同；单次
  最多 4 条轮廓、每条 1024 点。齿轮这类带孔图形用它绘制。

- 生命周期：`beforeResize` / `afterResize` / `hasTarget` / `deinit` 与 d2d 语义一致。
- 选择依据：渲染器是编译期二选一，UI 层不感知差异；调试渲染差异或
  避免 GPU 管线时用它。
