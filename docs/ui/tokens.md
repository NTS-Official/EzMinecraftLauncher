# ui/winui3/tokens.zig

WinUI 3 设计语言：所有视觉常量的唯一来源，控件与页面只从这里取值。

## 调色板

```zig
const tokens = @import("ui/winui3/tokens.zig");
const pal = tokens.palette(.dark, .a);          // ThemeMode × Accent
r.fillRect(rect, tokens.Rgba.fromHex(0x0078D4).color(pal));
```

- `Rgba.fromHex(0xRRGGBB)`：颜色字面量；`.color(palette)` 转成 Direct2D `Color`。
- `Palette`：完整语义色（背景、卡片、描边、文字分级、滑块轨道、状态色……），
  按 `ThemeMode`（`.light` / `.dark`）取整套。
- `Accent`：7 档强调色阶（浅到深）；`default_accent = 0x0078D4`（Windows 蓝），
  系统强调色经 `theme` 注入同一档位结构。

## 字体

- `typography(style)` → `TypeStyle{ size, weight, family }`：
  `caption`(12) / `body`(14) / `body_strong` / `subtitle`(20) / `title`(28) / `display`。
- `Weight`：`regular` / `semibold`；`Fonts`：`ui`（Segoe UI Variable）/
  `display` / `mono`（Consolas）/ `icon`（Segoe Fluent Icons）。

## 几何与动效

- `radii`：控件 4 / 卡片 8 / 大面板 12 圆角。
- `spacing`：4 的倍数栅格（xs 4 / s 8 / m 12 / l 16 / xl 24）。
- `sizes`：行高、控件最小高度（如按钮 32 DIP）。
- `motion`：动效时长常量，与 `anim.zig` 的曲线配合（见 [anim.md](anim.md)）。

所有尺寸均为 DIP（设备无关像素），绘制时按 DPI 缩放。
