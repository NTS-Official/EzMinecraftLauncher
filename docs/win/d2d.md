# platform/win/d2d.zig

Direct2D + DirectWrite 渲染器（默认渲染后端）。目标是合成管线后备缓冲的
`ID2D1DeviceContext`，绘制即时模式，无场景图。

## 基础类型

```zig
const color = d2d.Color.hex(0x1B1B1B);          // RRGGBB → Color
const c2  = color.withAlpha(0.6);
const rect = d2d.Rect{ .x = 0, .y = 0, .w = 100, .h = 40 };
rect.contains(px, py); rect.inset(4); rect.right(); rect.bottom();
const pt = d2d.Point{ .x = 8, .y = 8 };          // 路径/几何用点
```

- `Align`：文本水平/垂直对齐；`Family`：`ui` / `display` / `mono` / `icon`；
  `TextOpts`：`TextOpts{ .size = 14, .bold = false, .align = .left, .color = ... }`。

## Renderer

```zig
var r = try d2d.Renderer.init(&composition);
defer r.deinit();
r.beforeResize();                      // 交换链重建前释放 target
// ... composition.resize ...
r.afterResize();                       // 重新从后备缓冲建 target
r.begin(background);
r.fillRound(rect, tokens.radii.card, color);
r.text("启动", rect, .{ .size = 14, .align = .center });
_ = r.end();                           // false = 无变化，跳过 present
r.present();
```

绘制原语：

| 方法 | 作用 |
| --- | --- |
| `fillRect` / `fillRound` / `fillRoundTopLeft` | 矩形 / 圆角 / 单侧圆角填充 |
| `strokeRound` / `strokeVerticalGradient` | 圆角描边 / 渐变描边 |
| `fillVerticalGradient` | 两色纵向渐变（Mica 叠加层用） |
| `line` | 线段 |
| `pushClip` / `popClip` | 裁剪栈 |
| `pushOpacity` / `popOpacity` | 图层不透明度（`ID2D1Layer` + `D2D1_LAYER_PARAMETERS1`，最多 2 层嵌套） |
| `fillContours` | 用 `[]const []const Point` 描述多个闭合轮廓，偶奇填充可挖洞（圆环、齿轮） |
| `rotateAround` / `resetTransform` | 旋转（进度环）/ 复位 |
| `text(str, rect, opts)` / `measure(str, size, bold, family)` | 文本绘制 / 宽度测量 |

`formatFor`：DirectWrite 格式缓存，按 (字号, 粗细, 字族) 键最多 12 个，
首次用到才创建（懒加载，见 [overview.md](../overview.md)）。

`windowDpi(hwnd)`：读取窗口 DPI，供 DIP 换算。
